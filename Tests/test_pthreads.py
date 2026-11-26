#!/usr/bin/env python3
"""Run unmodified musl pthreads on Kamome and verify exact resource recovery."""
from __future__ import annotations

import argparse
import os
from pathlib import Path
import re
import shutil
import sys

from test_qemu import SerialGuest, TestFailure, free_bytes, normalized, require

MARKERS = (
    "PASS PTHREAD unsupported PI reports ENOTSUP without changing attributes or futex words",
    "PASS PTHREAD ordinary and recursive mutex contention after rejected PI",
    "PASS PTHREAD 40 concurrent tasks, TID/TGID, TLS, errno, keys, once, barrier, mutex, semaphore",
    "PASS PTHREAD condition signal/broadcast requeue, timed waits, rwlock, recursive/errorcheck mutexes",
    "PASS PTHREAD shared file table, cwd and umask",
    "PASS PTHREAD detached task/stack reclamation, deferred cancellation and cleanup",
    "PASS PTHREAD shared dispositions, inherited/per-task masks, process pending delivery and tgkill",
    "PASS PTHREAD shared signal claims one pselect waiter and restores every mask",
    "PASS PTHREAD worker fork/exec, leader exit survival, exit_group and fatal group termination",
    "PASS PTHREAD clone rejects invalid flags/pointers without partial tasks",
    "PTHREAD TESTS PASSED",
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
    parser.add_argument("--timeout", type=float, default=60.0)
    parser.add_argument("--cycles", type=int, default=3)
    parser.add_argument("--log", type=Path, default=root / "build/pthread-uart.log")
    args = parser.parse_args()
    require(args.cycles >= 1, "--cycles must be positive")
    require(args.kernel.is_file(), f"missing kernel: {args.kernel}")
    qemu = shutil.which(args.qemu)
    require(qemu is not None, f"QEMU executable not found: {args.qemu}")
    guest = SerialGuest([
        qemu, "-machine", "virt,secure=off,virtualization=off,gic-version=2",
        "-cpu", "cortex-a53", "-m", "2048M", "-smp", "1", "-display", "none",
        "-monitor", "none", "-serial", "stdio", "-nic", "none",
        "-global", "virtio-mmio.force-legacy=false", "-device", "virtio-rng-device",
        "-append", "kamome.rescue=1", "-kernel", str(args.kernel),
    ], b"kamome> ", args.timeout)
    try:
        boot = guest.expect()
        require("Kamome 0.5" in boot, "expected Kamome 0.5")
        require("SELFTEST PASS" in boot, "kernel boot selftests failed")
        baseline_pages = used_pages(guest.command("vm"))
        baseline_heap = free_bytes(guest.command("mem"))
        for cycle in range(args.cycles):
            output = guest.command("run /bin/pthread-test", timeout=args.timeout)
            require("PTHREAD FAIL" not in output, f"pthread test failed: {output!r}")
            for marker in MARKERS:
                require(marker in output.splitlines(), f"missing marker {marker!r}: {output!r}")
            require(re.search(r"process \d+ exited status=0", output) is not None,
                    "pthread test did not exit successfully")
            guest.command("sleep 20")
            require(used_pages(guest.command("vm")) == baseline_pages,
                    "pthread test leaked an address space, stack or mapped page")
            require(free_bytes(guest.command("mem")) == baseline_heap,
                    "pthread test leaked kernel stacks, task/process records or signal state")
            processes = guest.command("processes")
            require(re.search(r"(?m)^\d+ \d+ (?:live|stopped|zombie) ", processes) is None,
                    "pthread test left a task, process or zombie behind")
            print(f"PASS real musl pthreads and exact resource recovery, cycle {cycle+1}", flush=True)
        guest.send(b"shutdown\n")
        require(guest.wait_exit() == 0, "QEMU poweroff failed")
        print("ALL PTHREAD TESTS PASSED", flush=True)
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
