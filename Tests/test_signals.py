#!/usr/bin/env python3
"""Boot the actual kernel and exercise its EL0 signal ABI and resource cleanup."""
from __future__ import annotations

import argparse
import os
from pathlib import Path
import re
import shutil
import sys

from test_qemu import SerialGuest, TestFailure, free_bytes, normalized, require


MARKERS = (
    "PASS SIGNAL handler, SA_SIGINFO, both restorer paths",
    "PASS SIGNAL mask, pending, uncatchable signals, argument checks",
    "PASS SIGNAL sigsuspend atomic mask and restoration",
    "PASS SIGNAL nesting, alternate stack, SA_RESETHAND",
    "PASS SIGNAL real-time FIFO and sigqueue values",
    "PASS SIGNAL full GPR and 128-bit SIMD restoration",
    "PASS SIGNAL fault siginfo, ucontext PC, safe PSTATE",
    "PASS SIGNAL forged frames and blocked faults kill only child",
    "PASS SIGNAL blocking read EINTR, SA_RESTART, nanosleep remainder",
    "PASS SIGNAL ppoll temporary mask, readiness, timeout, EINTR, restore",
    "PASS SIGNAL SIGCHLD, stop/continue, wait events, auto-reap",
    "PASS SIGNAL fork isolation and exec dispositions/mask/pending",
    "SIGNALTEST PASS",
)


def used_pages(output: str) -> int:
    match = re.search(r"\bused_pages=(\d+)", output)
    require(match is not None, f"missing page accounting: {output!r}")
    return int(match.group(1))


def main() -> int:
    root = Path(__file__).resolve().parent.parent
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("kernel", nargs="?", type=Path, default=root / "build/kernel.elf")
    parser.add_argument("--qemu", default=os.environ.get("QEMU", "qemu-system-aarch64"))
    parser.add_argument("--timeout", type=float, default=20.0)
    parser.add_argument("--cycles", type=int, default=2)
    parser.add_argument("--log", type=Path, default=root / "build/signal-uart.log")
    args = parser.parse_args()
    require(args.cycles >= 1, "--cycles must be positive")
    require(args.kernel.is_file(), f"missing kernel: {args.kernel}")
    qemu = shutil.which(args.qemu)
    require(qemu is not None, f"QEMU executable not found: {args.qemu}")
    command = [
        qemu, "-machine", "virt,secure=off,virtualization=off,gic-version=2",
        "-cpu", "cortex-a53", "-m", "2048M", "-smp", "1", "-display", "none",
        "-monitor", "none", "-serial", "stdio", "-nic", "none", "-global", "virtio-mmio.force-legacy=false", "-device", "virtio-rng-device",
        "-append", "kamome.rescue=1", "-kernel", str(args.kernel),
    ]
    guest = SerialGuest(command, b"kamome> ", args.timeout)
    try:
        boot = guest.expect()
        require("Kamome 0.5" in boot, "expected Kamome 0.5")
        require("SELFTEST PASS" in boot, "kernel boot selftests failed")
        baseline_pages = used_pages(guest.command("vm"))
        baseline_heap = free_bytes(guest.command("mem"))
        for cycle in range(args.cycles):
            output = guest.command("run /bin/signal-test", timeout=args.timeout)
            require("FAIL SIGNAL" not in output, f"signal test failed: {output!r}")
            for marker in MARKERS:
                require(marker in output.splitlines(), f"missing marker {marker!r}: {output!r}")
            require(re.search(r"process \d+ exited status=0", output) is not None,
                    "signal test did not exit successfully")
            guest.command("sleep 10")
            require(used_pages(guest.command("vm")) == baseline_pages,
                    "signal/process test leaked physical pages")
            require(free_bytes(guest.command("mem")) == baseline_heap,
                    "signal/process test leaked heap allocations or kernel stacks")
            processes = guest.command("processes")
            require(re.search(r"(?m)^\d+ \d+ (?:live|stopped|zombie) ", processes) is None,
                    "signal test left processes behind")
            print(f"PASS signal ABI and exact resource recovery, cycle {cycle+1}", flush=True)
        guest.send(b"shutdown\n")
        require(guest.wait_exit() == 0, "QEMU poweroff failed")
        print("ALL SIGNAL TESTS PASSED", flush=True)
        return 0
    finally:
        guest.close()
        args.log.parent.mkdir(parents=True, exist_ok=True)
        args.log.write_text(normalized(bytes(guest.transcript)), encoding="utf-8")


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (TestFailure, OSError) as error:
        print(f"FAIL: {error}", file=sys.stderr)
        sys.exit(1)
