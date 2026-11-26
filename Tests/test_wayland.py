#!/usr/bin/env python3
"""Run actual upstream Wayland client/server libraries in the Kamome guest."""
from __future__ import annotations

import argparse
import os
from pathlib import Path
import re
import shutil
import sys

from test_qemu import SerialGuest, TestFailure, free_bytes, normalized, require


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
    parser.add_argument("--core-only", action="store_true", help="run registry/sync/dispatch before shared-memory support is available")
    parser.add_argument("--log", type=Path, default=root / "build/wayland-uart.log")
    args = parser.parse_args()
    require(args.cycles >= 1 and args.kernel.is_file(), "need a kernel and positive cycle count")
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
        invocation = "run /bin/wayland-test" + (" --core-only" if args.core_only else "")
        markers = [
            "Wayland upstream 1.24.0, libffi 3.4.6, static musl, AArch64",
            "PASS WAYLAND upstream timerfd event source and absolute deadline",
            "PASS WAYLAND upstream registry, generated bindings, sync roundtrip",
            "PASS WAYLAND server dispatch, client lifecycle, resource teardown",
            "WAYLAND CORE PASS" if args.core_only else "WAYLANDTEST PASS",
        ]
        if not args.core_only:
            markers.append("PASS WAYLAND SCM_RIGHTS, wl_shm pool, live shared pixels, frame and release")
        for cycle in range(args.cycles):
            output = guest.command(invocation, timeout=args.timeout)
            require("FAIL WAYLAND" not in output, f"Wayland integration failed: {output!r}")
            for marker in markers:
                require(marker in output.splitlines(), f"missing marker {marker!r}: {output!r}")
            require(re.search(r"process \d+ exited status=0", output) is not None,
                    "Wayland integration program did not exit successfully")
            guest.command("sleep 10")
            require(used_pages(guest.command("vm")) == baseline_pages, "Wayland test leaked physical pages")
            require(free_bytes(guest.command("mem")) == baseline_heap, "Wayland test leaked kernel allocations or IPC objects")
            processes = guest.command("processes")
            require(re.search(r"(?m)^\d+ \d+ (?:live|stopped|zombie) ", processes) is None,
                    "Wayland test left processes behind")
            print(f"PASS upstream Wayland {'core' if args.core_only else 'SHM'} and exact resource recovery, cycle {cycle+1}", flush=True)
        guest.send(b"shutdown\n")
        require(guest.wait_exit() == 0, "QEMU poweroff failed")
        print("ALL WAYLAND TESTS PASSED", flush=True)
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
