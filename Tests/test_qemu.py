#!/usr/bin/env python3
"""Exercise the freestanding Kamome kernel through a real QEMU serial port.

No Python dependencies. QEMU is a system emulator here, never user-mode QEMU.
This test intentionally verifies externally visible behavior rather than mirroring
kernel implementation details. Run from the repository root or pass an ELF path.
"""
from __future__ import annotations

import argparse
import os
from pathlib import Path
import re
import selectors
import shlex
import shutil
import subprocess
import sys
import time


class TestFailure(RuntimeError):
    pass


def require(condition: bool, message: str) -> None:
    if not condition:
        raise TestFailure(message)


def normalized(data: bytes) -> str:
    return data.decode("utf-8", errors="replace").replace("\r", "")


class SerialGuest:
    """Bounded synchronous command exchange over QEMU's actual emulated UART."""

    def __init__(self, command: list[str], prompt: bytes, timeout: float):
        self.prompt = prompt
        self.timeout = timeout
        self.transcript = bytearray()
        self.cursor = 0
        self.process = subprocess.Popen(
            command, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT, bufsize=0,
        )
        assert self.process.stdout is not None
        self.selector = selectors.DefaultSelector()
        self.selector.register(self.process.stdout, selectors.EVENT_READ)
        self.eof = False

    def receive(self, timeout: float) -> None:
        if self.eof:
            return
        for key, _ in self.selector.select(max(0.0, timeout)):
            data = os.read(key.fd, 65536)
            if data:
                self.transcript.extend(data)
            else:
                self.eof = True
                self.selector.unregister(key.fileobj)

    def expect(self, token: bytes | None = None, timeout: float | None = None) -> str:
        target = self.prompt if token is None else token
        deadline = time.monotonic() + (self.timeout if timeout is None else timeout)
        while True:
            end = self.transcript.find(target, self.cursor)
            if end >= 0:
                end += len(target)
                result = bytes(self.transcript[self.cursor:end])
                self.cursor = end
                text = normalized(result)
                require("KERNEL PANIC" not in text.upper(), "kernel panic in UART output")
                require("KERNEL EXCEPTION" not in text.upper(), "unhandled kernel exception in UART output")
                return text
            if self.eof:
                raise TestFailure(
                    f"QEMU exited ({self.process.poll()}) before {target!r}; "
                    f"tail: {normalized(bytes(self.transcript[-1500:]))!r}"
                )
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                raise TestFailure(
                    f"timed out waiting for {target!r}; "
                    f"tail: {normalized(bytes(self.transcript[-1500:]))!r}"
                )
            self.receive(min(remaining, 0.25))

    def send(self, data: bytes) -> None:
        assert self.process.stdin is not None
        require(self.process.poll() is None, "cannot send to an exited QEMU process")
        try:
            self.process.stdin.write(data)
            self.process.stdin.flush()
        except BrokenPipeError as exc:
            raise TestFailure("QEMU closed its serial input unexpectedly") from exc

    def command(self, line: str, *, timeout: float | None = None) -> str:
        self.send(line.encode("ascii") + b"\n")
        return self.expect(timeout=timeout)

    def raw_command(self, data: bytes, *, timeout: float | None = None) -> str:
        self.send(data)
        return self.expect(timeout=timeout)

    def wait_exit(self, timeout: float | None = None) -> int:
        deadline = time.monotonic() + (self.timeout if timeout is None else timeout)
        while self.process.poll() is None or not self.eof:
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                raise TestFailure("QEMU did not power off before the deadline")
            self.receive(min(remaining, 0.1))
        return self.process.returncode

    def close(self) -> None:
        if self.process.poll() is None:
            self.process.terminate()
            try:
                self.process.wait(timeout=2)
            except subprocess.TimeoutExpired:
                self.process.kill()
                self.process.wait(timeout=2)
        # Drain what remains so failed test logs include the final diagnostic.
        deadline = time.monotonic() + 0.25
        while not self.eof and time.monotonic() < deadline:
            self.receive(0.02)
        self.selector.close()
        if self.process.stdin:
            self.process.stdin.close()
        if self.process.stdout:
            self.process.stdout.close()


def expect_line(output: str, line: str) -> None:
    require(line in output.splitlines(), f"expected output line {line!r}; got {output!r}")


def expect_error(output: str, fragment: str | None = None) -> None:
    lower = output.lower()
    require("error" in lower or "usage:" in lower, f"expected an error; got {output!r}")
    if fragment:
        require(fragment.lower() in lower, f"expected error containing {fragment!r}; got {output!r}")


def free_bytes(output: str) -> int:
    match = re.search(r"\bfree\s*[:=]\s*([0-9]+)", output, re.IGNORECASE)
    require(match is not None, f"cannot parse heap free bytes from {output!r}")
    return int(match.group(1))  # type: ignore[union-attr]


def spawned_id(output: str) -> int:
    match = re.search(r"\bspawned(?:\s+job|\s+task|\s+thread)?\s*(?:[:=#]\s*)?([0-9]+)", output, re.IGNORECASE)
    require(match is not None, f"cannot parse spawned task ID from {output!r}")
    return int(match.group(1))  # type: ignore[union-attr]


def thread_rows(output: str) -> dict[int, dict[str, int | str]]:
    require("ID STATE SWITCHES PREEMPTIONS WORK NAME" in output,
            f"missing preemptive thread table header in {output!r}")
    rows = {}
    for match in re.finditer(r"(?m)^(\d+)\s+(\S+)\s+(\d+)\s+(\d+)\s+(\d+)\s+(\S+)\s*$", output):
        identifier, state, switches, preemptions, work, name = match.groups()
        rows[int(identifier)] = {
            "state": state, "switches": int(switches),
            "preemptions": int(preemptions), "work": int(work), "name": name,
        }
    return rows


def timer_ticks(output: str) -> int:
    match = re.search(r"timer: ticks=(\d+) hz=(\d+) quantum_ms=(\d+)", output)
    require(match is not None, f"missing timer interrupt report in {output!r}")
    require(match.group(2) == "200" and match.group(3) == "5",  # type: ignore[union-attr]
            "unexpected configured scheduler timer frequency")
    return int(match.group(1))  # type: ignore[union-attr]


def mutex_result(output: str) -> None:
    match = re.search(r"PASS mutex: counter=(\d+) expected=(\d+) blocked=(\d+)", output)
    require(match is not None, "mutex test did not expose its shared-counter and contention result")
    require(match.group(1) == match.group(2) == "64" and int(match.group(3)) > 0,  # type: ignore[union-attr]
            "mutex workers did not produce the exact shared counter under actual contention")


def mark(name: str) -> None:
    print(f"PASS {name}", flush=True)


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    root = Path(__file__).resolve().parent.parent
    parser.add_argument("elf", nargs="?", type=Path, default=root / "build/kernel.elf")
    parser.add_argument("--qemu", default=os.environ.get("QEMU", "qemu-system-aarch64"),
                        help="QEMU executable (or set QEMU)")
    parser.add_argument("--prompt", default="kamome> ")
    parser.add_argument("--timeout", type=float, default=15.0,
                        help="host seconds per serial exchange")
    parser.add_argument("--log", type=Path, help="save complete UART transcript even on failure")
    parser.add_argument("--stress", action="store_true", help="also exercise capacity and repeated reuse")
    args = parser.parse_args()
    require(args.elf.is_file(), f"ELF does not exist: {args.elf}")
    require(args.timeout > 0, "timeout must be positive")
    qemu = shutil.which(args.qemu)
    require(qemu is not None, f"QEMU executable not found: {args.qemu}")
    command = [
        qemu, "-machine", "virt,secure=off,virtualization=off,gic-version=2",
        "-cpu", "cortex-a53", "-m", "2048M", "-smp", "1",
        "-display", "none", "-monitor", "none", "-serial", "stdio", "-nic", "none", "-global", "virtio-mmio.force-legacy=false", "-device", "virtio-rng-device",
        "-kernel", str(args.elf.resolve()), "-append", "kamome.rescue=1",
    ]
    print("QEMU:", shlex.join(command), flush=True)
    guest = SerialGuest(command, args.prompt.encode("ascii"), args.timeout)
    try:
        run_suite(guest, stress=args.stress)
        print("ALL TESTS PASSED", flush=True)
        return 0
    except (TestFailure, OSError) as exc:
        print(f"FAIL {exc}", file=sys.stderr, flush=True)
        print("--- UART tail ---", file=sys.stderr)
        print(normalized(bytes(guest.transcript[-6000:])), file=sys.stderr)
        return 1
    finally:
        guest.close()
        if args.log is not None:
            args.log.parent.mkdir(parents=True, exist_ok=True)
            args.log.write_text(normalized(bytes(guest.transcript)), encoding="utf-8")
            print(f"UART transcript: {args.log}", flush=True)


def run_suite(guest: SerialGuest, *, stress: bool) -> None:
    boot = guest.expect()
    require("Kamome 0.5" in boot, "missing Kamome 0.5 boot banner")
    require("AArch64 EL1" in boot, "kernel did not report an EL1 AArch64 boot")
    require("scheduler: smp preemptive" in boot.lower(), "missing SMP preemptive scheduler boot report")
    mark("bare-metal EL1 boot and UART shell")

    info = guest.command("uname")
    require("Embedded Swift" in info and "aarch64" in info, "unexpected uname output")
    require("Exception level: EL1" in info, "uname did not read the expected exception level")
    help_text = guest.command("help")
    for name in ("write", "cat", "rm", "ps", "spawn", "burn", "join", "threads", "threadtest", "kill", "selftest", "shutdown"):
        require(name in help_text, f"help does not expose {name}")
    expect_line(guest.command("echo serial-roundtrip"), "serial-roundtrip")
    # A single host write can contain several complete input lines. The kernel
    # must preserve them across its explicit fairness yields.
    guest.send(b"echo batch-one\necho batch-two\necho batch-three\n")
    for expected in ("batch-one", "batch-two", "batch-three"):
        expect_line(guest.expect(), expected)
    uptime = guest.command("uptime")
    match = re.search(r"uptime: ([0-9]+) ms", uptime)
    require(match is not None, "uptime did not report a numeric hardware-clock value")
    first_uptime = int(match.group(1))  # type: ignore[union-attr]
    guest.command("sleep 10")
    match = re.search(r"uptime: ([0-9]+) ms", guest.command("uptime"))
    require(match is not None and int(match.group(1)) >= first_uptime + 10,
            "hardware clock did not advance across sleep")
    expect_error(guest.command("unknown-test-command"), "unknown command")
    expect_error(guest.command("write"), "usage:")
    mark("shell commands, argument validation, and hardware uptime")

    guest.command("sleep 10")
    before_selftest = free_bytes(guest.command("mem"))
    expect_line(guest.command("write _selftest_A USER_DATA"), "wrote 9 bytes")
    selftest = guest.command("selftest")
    require("PASS registers: GPR, all 32 SIMD, FPCR/FPSR across timer IRQs" in selftest,
            "asynchronous register preservation self-test did not pass")
    require("PASS SMP:" in selftest and "PASS threads:" in selftest and "PASS mutex:" in selftest,
            "SMP, thread and mutex self-tests did not pass")
    mutex_result(selftest)
    require("PASS ramfs: empty file, 1024-byte limit, atomic rejection, reclaim" in selftest,
            "filesystem API boundary self-test did not pass")
    expect_line(guest.command("cat _selftest_A"), "USER_DATA")
    expect_line(guest.command("rm _selftest_A"), "removed")
    require("SELFTEST PASS" in selftest and "selftest: PASS" in selftest,
            "in-kernel self-tests did not report success")
    require("SELFTEST FAIL" not in selftest and "selftest: FAIL" not in selftest,
            "in-kernel self-tests reported failure")
    guest.command("sleep 10")
    baseline = free_bytes(guest.command("mem"))
    require(baseline > 0, "kernel reports no free heap space")
    require(baseline == before_selftest, "kernel self-tests or their fixture leaked memory")
    mark("allocator, preemptive threads, mutex, filesystem boundaries, and nondestructive self-tests")

    threadtest = guest.command("threadtest")
    require("THREADTEST PASS" in threadtest and "THREADTEST FAIL" not in threadtest,
            "dedicated thread/register/mutex self-test did not pass")
    require("PASS registers: GPR, all 32 SIMD, FPCR/FPSR across timer IRQs" in threadtest,
            "dedicated test did not verify complete asynchronous register state")
    mutex_result(threadtest)
    guest.command("sleep 20")
    require(free_bytes(guest.command("mem")) == baseline,
            "dedicated thread self-test leaked memory")
    mark("dedicated thread, register-context, join, and mutex self-tests")

    listing = guest.command("ls")
    require(re.search(r"(?m)^readme\s+[0-9]+ bytes$", listing) is not None,
            "seed readme missing from RAM filesystem")
    expect_line(guest.command("write test alpha"), "wrote 5 bytes")
    expect_line(guest.command("cat test"), "alpha")
    expect_line(guest.command("write test beta-replaced"), "wrote 13 bytes")
    read_back = guest.command("cat test")
    expect_line(read_back, "beta-replaced")
    require("alpha" not in read_back, "overwriting a file left stale content")
    expect_line(guest.command("rm test"), "removed")
    expect_error(guest.command("cat test"), "file not found")
    expect_error(guest.command("rm test"), "file not found")
    expect_error(guest.command("write ../bad nope"), "invalid filename")
    expect_error(guest.command("write . nope"), "invalid filename")
    expect_error(guest.command("write .. nope"), "invalid filename")
    require(free_bytes(guest.command("mem")) == baseline,
            "file create/overwrite/delete did not reclaim its heap allocation")
    mark("RAM filesystem create/read/overwrite/delete and reclamation")

    expect_line(guest.raw_command(b"echo bacx\x7fk\n"), "back")
    expect_line(guest.raw_command(b"echo crlf\r\n"), "crlf")
    expect_line(guest.command("echo after-crlf"), "after-crlf")
    cancelled = guest.raw_command(b"write cancelled should-not-exist\x03")
    require("^C" in cancelled, "Ctrl-C did not cancel the input line")
    expect_error(guest.command("cat cancelled"), "file not found")
    overlong = guest.raw_command(b"write overflow " + b"x" * 270 + b"\n")
    expect_error(overlong, "line too long")
    expect_error(guest.command("cat overflow"), "file not found")
    expect_line(guest.command("echo after-overflow"), "after-overflow")
    mark("backspace, CRLF, cancellation, and non-executing overflow rejection")

    processes = guest.command("ps")
    rows = thread_rows(processes)
    require(any(row["name"] == "shell" for row in rows.values()),
            "scheduler did not report its real shell task")
    first_ticks = timer_ticks(processes)
    guest.command("sleep 30")
    require(timer_ticks(guest.command("threads")) > first_ticks,
            "timer interrupts did not advance while the shell was sleeping")
    expect_line(guest.command("echo awake-after-idle"), "awake-after-idle")
    mark("timer interrupts wake sleeping threads and keep idle UART responsive")
    start = len(guest.transcript)
    job = spawned_id(guest.command("spawn 5 3"))
    guest.command("sleep 80")
    job_output = normalized(bytes(guest.transcript[start:]))
    ticks = re.findall(r"\[job " + str(job) + r"\] tick ([0-9]+)", job_output)
    require(ticks == ["1", "2", "3"],
            f"expected three independent task iterations while shell slept; got {ticks}")
    require(free_bytes(guest.command("mem")) == baseline,
            "completed task stack was not reclaimed")
    mark("separate-stack demo thread runs while shell sleeps")

    doomed = spawned_id(guest.command("spawn 1000 100"))
    processes = guest.command("ps")
    require(re.search(r"(?m)^" + str(doomed) + r"\s+", processes) is not None,
            "spawned task missing from scheduler table")
    expect_line(guest.command(f"kill {doomed}"), f"killed task {doomed}")
    guest.command("sleep 10")
    expect_error(guest.command(f"kill {doomed}"), "task not found or protected")
    require(free_bytes(guest.command("mem")) == baseline,
            "killed task stack was not reclaimed")
    mark("task listing, cancellation, and stack reclamation")

    test_preemption_and_join(guest, baseline)

    # More creations than there are scheduler slots proves completed slots are reused.
    for _ in range(100 if not stress else 120):
        spawned_id(guest.command("spawn 1 1"))
        guest.command("sleep 15")
    guest.command("sleep 10")
    require(free_bytes(guest.command("mem")) == baseline,
            "repeated task completion leaks memory")
    mark("scheduler slot reuse without heap growth")

    if stress:
        # Joinable completion metadata follows a different path from detached
        # demos. Reuse more records than the 96-thread table can hold at once.
        for _ in range(100):
            identifier = spawned_id(guest.command("burn 1"))
            expect_line(guest.command(f"join {identifier}"), f"joined thread {identifier} exit=0")
        require(free_bytes(guest.command("mem")) == baseline,
                "repeated joining leaked completion records or thread stacks")
        mark("joinable completion records and stacks are reusable beyond table capacity")
        stress_filesystem(guest, baseline)

    # Reboot must reset RAM-resident state and return through the true boot path.
    expect_line(guest.command("write volatile reset-me"), "wrote 8 bytes")
    reboot = guest.command("reboot")
    require("Kamome 0.5" in reboot and "AArch64 EL1" in reboot,
            "PSCI reboot did not execute the kernel entry path again")
    expect_error(guest.command("cat volatile"), "file not found")
    mark("PSCI reboot and volatile filesystem reset")

    guest.send(b"shutdown\n")
    require(guest.wait_exit() == 0, "QEMU did not exit cleanly after PSCI poweroff")
    mark("PSCI poweroff exits the emulator")


def test_preemption_and_join(guest: SerialGuest, baseline: int) -> None:
    # A burn thread's work loop contains no yield or sleep. With cooperative-only
    # execution, the first burn must finish before the shell can create another;
    # therefore two simultaneously live, progressing burns prove involuntary
    # scheduling without depending on the host's wall-clock performance.
    first = spawned_id(guest.command("burn 1500"))
    second = spawned_id(guest.command("burn 1500"))
    expect_line(guest.command("echo responsive-during-burn"), "responsive-during-burn")
    guest.command("sleep 40")
    rows = thread_rows(guest.command("ps"))
    for identifier in (first, second):
        require(identifier in rows, f"CPU-bound thread {identifier} missing from ps")
        row = rows[identifier]
        require(row["name"] == "burn" and row["state"] in ("ready", "running"),
                f"CPU-bound thread {identifier} is not still runnable: {row}")
        require(int(row["work"]) > 0 and int(row["preemptions"]) > 0,
                f"CPU-bound thread {identifier} did not work and get preempted: {row}")
    expect_line(guest.command(f"join {first}"), f"joined thread {first} exit=0")
    # Deliberately wait until the second is already finished before joining it.
    # Its completion record must survive stack reclamation, making the late join
    # a verified state transition rather than merely a possible timing outcome.
    deadline = time.monotonic() + guest.timeout
    while True:
        late = thread_rows(guest.command("ps")).get(second)
        require(late is not None, "unjoined completion record was reaped")
        if late["state"] == "finished":
            break
        require(time.monotonic() < deadline, "second CPU-bound thread did not finish")
        guest.command("sleep 20")
    expect_line(guest.command(f"join {second}"), f"joined thread {second} exit=0")
    expect_error(guest.command(f"join {first}"))
    guest.command("sleep 10")
    require(free_bytes(guest.command("mem")) == baseline,
            "joined CPU-bound threads leaked stack or metadata allocations")
    mark("two no-yield CPU-bound threads are preempted while the shell remains responsive")
    mark("join blocks to completion, retains finished results, and consumes each result once")

    doomed = spawned_id(guest.command("burn 60000"))
    guest.command("sleep 20")
    row = thread_rows(guest.command("ps")).get(doomed)
    require(row is not None and int(row["preemptions"]) > 0 and int(row["work"]) > 0,
            "cancellation fixture was not an actually preempted CPU-bound thread")
    expect_line(guest.command(f"kill {doomed}"), f"killed task {doomed}")
    expect_line(guest.command(f"join {doomed}"), f"joined thread {doomed} exit=-1")
    expect_error(guest.command(f"kill {doomed}"), "task not found or protected")
    require(free_bytes(guest.command("mem")) == baseline,
            "cancelled preempted thread stack was not reclaimed")
    expect_error(guest.command("burn 0"))
    expect_error(guest.command("burn 60001"))
    expect_error(guest.command("join 0"))
    mark("kill safely cancels a preempted thread and join reports cancellation")


def stress_filesystem(guest: SerialGuest, baseline: int) -> None:
    # Sixteen total entries includes the seeded readme.
    for index in range(15):
        payload = f"payload-{index}"
        expect_line(guest.command(f"write capacity{index} {payload}"),
                    f"wrote {len(payload)} bytes")
    expect_error(guest.command("write excess no-room"), "filesystem full")
    # Existing entries remain replaceable at capacity, and failed creation must
    # neither corrupt an existing file nor consume heap space.
    expect_line(guest.command("write capacity0 replacement"), "wrote 11 bytes")
    expect_line(guest.command("cat capacity0"), "replacement")
    for index in range(15):
        expect_line(guest.command(f"rm capacity{index}"), "removed")
    require(free_bytes(guest.command("mem")) == baseline,
            "filesystem capacity/reuse leaked storage")
    for index in range(40):
        payload = "x" * (1 + (index * 37) % 200)
        expect_line(guest.command(f"write churn {payload}"), f"wrote {len(payload)} bytes")
        expect_line(guest.command("cat churn"), payload)
        expect_line(guest.command("rm churn"), "removed")
    require(free_bytes(guest.command("mem")) == baseline,
            "repeated file creation and deletion leaked storage")
    mark("filesystem full handling, overwrite at capacity, and repeated reuse")


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except (TestFailure, OSError) as exc:
        print(f"FAIL {exc}", file=sys.stderr)
        raise SystemExit(1)
