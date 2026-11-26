#!/usr/bin/env python3
"""Exercise process controls, FUTEX_WAKE_OP and waitid child events in QEMU."""
from __future__ import annotations

import argparse
import os
from pathlib import Path
import re
import shutil
import sys

from test_qemu import SerialGuest, TestFailure, free_bytes, normalized, require

MARKERS = (
    "PASS PROCESS CONTROL NUL-terminated OOM parameter and invalid-write rollback",
    "PASS PROCESS CONTROL parent-death delivery, subreaper adoption, wait status and noninheritance",
    "PASS PROCESS CONTROL creating-thread death while parent process remains alive",
    "PASS FUTEX WAKE_OP all arithmetic, signed operands, wraparound, shifted operands and invalid-op semantics",
    "PASS FUTEX WAKE_OP all six signed old-value comparisons and real conditional waiters",
    "PASS FUTEX WAKE_OP exact Qt dual-queue profile, bounded counts, same-key deduplication and error no-wake",
    "PASS FUTEX WAKE_OP private key-only first address, writable target enforcement and fault atomicity",
    "PASS FUTEX WAKE_OP shared physical aliases, private virtual keys and fork address-space isolation",
    "PASS WAITID Linux siginfo ABI, nohang, repeated WNOWAIT, rusage, wait4 interoperation and null output",
    "PASS WAITID stopped and continued event consumption, real child UID and signal exit status",
    "PASS WAITID process-group selection and Linux per-thread and clone child filters",
    "PASS WAITID namespace-visible child identities and nested init reaping",
    "PASS WAITID real blocked waits, EINTR and SA_RESTART with signal delivery",
    "PROCESS CONTROL TESTS PASSED",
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
    parser.add_argument("--cycles", type=int, default=2)
    parser.add_argument("--log", type=Path, default=root / "build/process-control-uart.log")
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
            output = guest.command("run /bin/process-control-test", timeout=args.timeout)
            require("PROCESS CONTROL FAIL" not in output, f"Process control test failed: {output!r}")
            for marker in MARKERS:
                require(marker in output.splitlines(), f"missing marker {marker!r}: {output!r}")
            require(re.search(r"process \d+ exited status=0", output) is not None,
                    "Process control test did not exit successfully")
            guest.command("sleep 20")
            require(used_pages(guest.command("vm")) == baseline_pages,
                    "Process control test leaked an address space, stack or mapped page")
            require(free_bytes(guest.command("mem")) == baseline_heap,
                    "Process control test leaked kernel stacks, task/process records or signal state")
            processes = guest.command("processes")
            require(re.search(r"(?m)^\d+ \d+ (?:live|stopped|zombie) ", processes) is None,
                    "Process control test left a task, process or zombie behind")
            print(f"PASS Process controls, FUTEX_WAKE_OP, waitid and exact resource recovery, cycle {cycle+1}", flush=True)
        guest.send(b"shutdown\n")
        require(guest.wait_exit() == 0, "QEMU poweroff failed")
    finally:
        guest.close()
        args.log.parent.mkdir(parents=True, exist_ok=True)
        transcript = normalized(bytes(guest.transcript))
        args.log.write_text(transcript, encoding="utf-8")
        require(re.search(r"(?m)^(?:USER FAULT|OOM:|(?:KERNEL )?PANIC|KERNEL EXCEPTION)", transcript) is None,
                "process-control/futex/waitid test encountered an unexpected kernel event in its complete UART transcript")
    print("ALL PROCESS CONTROL TESTS PASSED", flush=True)
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (TestFailure, OSError) as error:
        print(f"FAIL: {error}", file=sys.stderr)
        sys.exit(1)
