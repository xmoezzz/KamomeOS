#!/usr/bin/env python3
"""Verify AF_UNIX/SCM_RIGHTS/eventfd/epoll through actual EL0 AArch64 syscalls."""
from __future__ import annotations

import argparse
import os
from pathlib import Path
import re
import shutil
import sys

from test_qemu import SerialGuest, TestFailure, free_bytes, normalized, require


MARKERS = (
    "PASS IPC UNIX stream, flags, pressure, shutdown",
    "PASS IPC pathname, abstract, accept4, peer credentials",
    "PASS IPC SCM_RIGHTS ownership, ordering, CLOEXEC, truncation",
    "PASS IPC batched 17 and 28 rights, aligned cmsgs, PEEK and shared offsets",
    "PASS IPC SCM_MAX_FD 253, 254 rejection, atomic failure and receiver truncation",
    "PASS IPC blocking accept, recvmsg, cross-process fd passing",
    "PASS IPC eventfd and epoll, ET, ONESHOT, fd reuse",
    "PASS IPC syscall pointer and ancillary validation",
    "PASS IPC cyclic descriptor recovery",
    "IPCTEST PASS",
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
    parser.add_argument("--timeout", type=float, default=30.0)
    parser.add_argument("--cycles", type=int, default=2)
    parser.add_argument("--log", type=Path, default=root / "build/ipc-uart.log")
    args = parser.parse_args()
    require(args.cycles >= 1, "--cycles must be positive")
    require(args.kernel.is_file(), f"missing kernel: {args.kernel}")
    qemu = shutil.which(args.qemu)
    require(qemu is not None, f"QEMU executable not found: {args.qemu}")
    command = [
        qemu, "-machine", "virt,secure=off,virtualization=off,gic-version=2",
        "-cpu", "cortex-a53", "-m", "2048M", "-smp", "1", "-display", "none",
        "-monitor", "none", "-serial", "stdio", "-nic", "none",
        "-global", "virtio-mmio.force-legacy=false", "-device", "virtio-rng-device",
        "-append", "kamome.rescue=1", "-kernel", str(args.kernel),
    ]
    guest = SerialGuest(command, b"kamome> ", args.timeout)
    try:
        boot = guest.expect()
        require("Kamome 0.5" in boot and "SELFTEST PASS" in boot, "kernel boot selftests failed")
        baseline_pages = used_pages(guest.command("vm"))
        baseline_heap = free_bytes(guest.command("mem"))
        for cycle in range(args.cycles):
            output = guest.command("run /bin/ipc-test", timeout=args.timeout)
            require("FAIL IPC" not in output, f"IPC test failed: {output!r}")
            for marker in MARKERS:
                require(marker in output.splitlines(), f"missing marker {marker!r}: {output!r}")
            require(re.search(r"process \d+ exited status=0", output) is not None,
                    "IPC test did not exit successfully")
            guest.command("sleep 10")
            require(used_pages(guest.command("vm")) == baseline_pages, "IPC test leaked physical pages")
            require(free_bytes(guest.command("mem")) == baseline_heap,
                    "IPC test leaked heap/socket buffers or ancillary descriptors")
            processes = guest.command("processes")
            require(re.search(r"(?m)^\d+ \d+ (?:live|stopped|zombie) ", processes) is None,
                    "IPC test left processes behind")
            print(f"PASS IPC ABI, blocking and exact resource recovery, cycle {cycle+1}", flush=True)
        guest.send(b"shutdown\n")
        require(guest.wait_exit() == 0, "QEMU poweroff failed")
        print("ALL IPC TESTS PASSED", flush=True)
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
