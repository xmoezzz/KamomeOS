#!/usr/bin/env python3
"""Run Kamome EL0/MMU/POSIX integration tests in full-system AArch64 QEMU.

The C test programs execute at EL0 and enter the Swift kernel with SVC #0.
This harness only exchanges bytes with the emulated UART and checks results.
It does not replace the kernel, emulate syscalls, or run the programs on Linux.
"""
from __future__ import annotations

import argparse
import os
from pathlib import Path
import re
import shlex
import shutil
import sys

from test_qemu import SerialGuest, TestFailure, expect_line, normalized, require


CORE_MARKERS = (
    "Kamome EL0 POSIX test program",
    "PASS POSIX identity, clocks, sleep, errno, unsupported calls",
    "PASS POSIX CPU clocks and normal scheduling policy",
    "PASS POSIX timers, blocked-signal overruns, directed notification and deletion",
    "PASS POSIX paths, directories, files, dup offsets, append, unlink lifetime",
    "PASS POSIX byte-range locks, fork ownership, blocking, close and exit release",
    "PASS POSIX blocking record lock deadlock detection",
    "PASS POSIX fork isolation, shared file offsets, pipe, poll, waitpid",
    "PASS POSIX vector pipe atomicity, blocking I/O, default SIGPIPE",
    "PASS exec child: argv, envp, auxv, same PID, inherited descriptor, CLOEXEC",
    "PASS POSIX execve image replacement, argv, envp, CLOEXEC",
    "PASS MMU page pool exhaustion, atomic rollback, zeroed reuse",
    "PASS MMU private mappings, protection, W^X, EFAULT, fault containment",
    "PASS POSIX default signal termination and preemptive user process",
    "PASS MMU thread pointer fork inheritance, switch isolation, exec reset",
    "POSIX TESTS PASSED",
)
FAULT_MODES = ("kernel", "unmapped", "writecode", "execute-data")


def mark(message: str) -> None:
    print(f"PASS {message}", flush=True)


def core_result(output: str) -> None:
    require("FAIL" not in output, f"EL0 tests reported failure: {output!r}")
    for marker in CORE_MARKERS:
        expect_line(output, marker)
    for mode in FAULT_MODES:
        expect_line(output, f"FAULT TEST: {mode}")
    require(re.search(r"process \d+ exited status=0\b", output) is not None,
            "shell did not reap the successful EL0 process")


def used_pages(output: str) -> int:
    match = re.search(r"mmu: page_size=4096 pool_pages=262144 used_pages=(\d+) free_pages=(\d+)", output)
    require(match is not None, f"cannot find physical page accounting in {output!r}")
    used, free = int(match.group(1)), int(match.group(2))  # type: ignore[union-attr]
    require(used + free == 262144, "physical page pool accounting is inconsistent")
    return used


def run_suite(guest: SerialGuest, *, repeat: int) -> None:
    boot = guest.expect()
    require("Kamome 0.5" in boot, "missing Kamome 0.5 banner")
    require("AArch64 EL1" in boot, "kernel did not report EL1")
    require(re.search(r"scheduler: (?:smp )?preemptive\b", boot, re.IGNORECASE) is not None,
            "preemptive scheduler not enabled")
    require("MMU: 4 KiB pages, per-process address spaces, kernel W^X" in boot,
            "kernel did not report the expected MMU configuration")
    mark("EL1 boot with MMU and preemptive scheduling")

    vm = guest.command("vmtest")
    require("VMTEST PASS" in vm and "FAIL" not in vm, f"VM self-test failed: {vm!r}")
    baseline_pages = used_pages(vm)
    mark("kernel page permissions, private clone, copy validation, reclaim")

    for iteration in range(repeat):
        output = guest.command("run /bin/posix-test")
        core_result(output)
        mark(f"EL0 C runtime and real syscall semantics ({iteration + 1}/{repeat})")
        expect_line(guest.command("echo kernel-still-alive"), "kernel-still-alive")

    # Exercise direct process launch as well as faults created by a user parent.
    # Each instruction must fault; returning from the probe prints FAIL instead.
    for mode in FAULT_MODES:
        output = guest.command(f"run /bin/fault-test {mode}")
        expect_line(output, f"FAULT TEST: {mode}")
        require("FAIL" not in output, f"forbidden EL0 access returned: {output!r}")
        require(re.search(r"process \d+ terminated signal=11\b", output) is not None,
                f"{mode} fault was not contained to its process: {output!r}")
        expect_line(guest.command("echo survived-user-fault"), "survived-user-fault")
    mark("kernel isolation, unmapped faults, read-only text, non-executable stack")

    convenience = guest.command("posixtest")
    core_result(convenience)
    require("POSIXTEST PASS" in convenience, "posixtest command did not report success")
    mark("POSIX shell self-test entry point and process slot reuse")

    vm = guest.command("vmtest")
    require("VMTEST PASS" in vm and "FAIL" not in vm,
            "VM self-test failed after process/fault cycles")
    require(used_pages(vm) == baseline_pages,
            "fork/exec/exit/fault cycles leaked physical pages or user page tables")
    mark("VM page pool fully reclaimed after fork, exec, exit and fault cycles")

    guest.send(b"shutdown\n")
    require(guest.wait_exit() == 0, "PSCI shutdown did not cleanly power off QEMU")
    mark("PSCI shutdown after user process tests")


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    root = Path(__file__).resolve().parent.parent
    parser.add_argument("elf", nargs="?", type=Path, default=root / "build/kernel.elf")
    parser.add_argument("--qemu", default=os.environ.get("QEMU", "qemu-system-aarch64"))
    parser.add_argument("--prompt", default="kamome> ")
    parser.add_argument("--timeout", type=float, default=30.0,
                        help="host seconds allowed per UART command")
    parser.add_argument("--log", type=Path, help="save complete UART output, including failures")
    parser.add_argument("--stress", action="store_true", help="repeat the core process suite eight times")
    parser.add_argument("--repeat", type=int, help="override number of direct core-suite repetitions")
    args = parser.parse_args()
    repeat = args.repeat if args.repeat is not None else (8 if args.stress else 1)
    require(args.elf.is_file(), f"ELF does not exist: {args.elf}")
    require(args.timeout > 0 and repeat > 0, "timeout and repeat count must be positive")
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
        run_suite(guest, repeat=repeat)
        print("ALL POSIX/MMU TESTS PASSED", flush=True)
        return 0
    except (TestFailure, OSError) as exc:
        print(f"FAIL {exc}", file=sys.stderr, flush=True)
        print(normalized(bytes(guest.transcript[-8000:])), file=sys.stderr)
        return 1
    finally:
        guest.close()
        if args.log is not None:
            args.log.parent.mkdir(parents=True, exist_ok=True)
            args.log.write_text(normalized(bytes(guest.transcript)), encoding="utf-8")
            print(f"UART transcript: {args.log}", flush=True)


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except (TestFailure, OSError) as error:
        print(f"FAIL {error}", file=sys.stderr)
        raise SystemExit(1)
