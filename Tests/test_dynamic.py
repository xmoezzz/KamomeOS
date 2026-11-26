#!/usr/bin/env python3
"""Run upstream dynamic musl, real DSO loading, thread TLS and fixed file mappings."""
from __future__ import annotations

import argparse
import os
from pathlib import Path
import re
import shutil
import sys

from test_qemu import SerialGuest, TestFailure, free_bytes, normalized, require

MARKERS = (
    "PASS DYNAMIC real musl interpreter, main auxv, needed DSO and startup TLS",
    "PASS DYNAMIC file MAP_FIXED, no-replace, private writes and surrounding mappings",
    "PASS DYNAMIC immutable private aliases, write upgrades and fork hardware isolation",
    "PASS DYNAMIC dlopen relocations, constructors and TLS in existing and new threads",
    "PASS DYNAMIC fork isolation, vfork exec and missing-interpreter atomic failure",
    "DYNAMIC TESTS PASSED",
)


def used_pages(output: str) -> int:
    match = re.search(r"\bused_pages=(\d+)", output)
    require(match is not None, f"missing page accounting: {output!r}")
    return int(match.group(1))


def main() -> int:
    root = Path(__file__).resolve().parent.parent
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("kernel", nargs="?", type=Path, default=root / "build/kernel.elf")
    parser.add_argument("--archive", type=Path, default=root / "build/desktop/runtime.kar")
    parser.add_argument("--qemu", default=os.environ.get("QEMU", "qemu-system-aarch64"))
    parser.add_argument("--timeout", type=float, default=60.0)
    parser.add_argument("--cycles", type=int, default=2)
    parser.add_argument("--log", type=Path, default=root / "build/dynamic-uart.log")
    args = parser.parse_args()
    require(args.cycles >= 1, "--cycles must be positive")
    require(args.kernel.is_file(), f"missing kernel: {args.kernel}")
    require(args.archive.is_file(), f"missing desktop runtime archive: {args.archive}")
    qemu = shutil.which(args.qemu)
    require(qemu is not None, f"QEMU executable not found: {args.qemu}")
    guest = SerialGuest([
        qemu, "-machine", "virt,secure=off,virtualization=off,gic-version=2",
        "-cpu", "cortex-a53", "-m", "3072M", "-smp", "1", "-display", "none",
        "-monitor", "none", "-serial", "stdio", "-nic", "none",
        "-global", "virtio-mmio.force-legacy=false", "-device", "virtio-rng-device",
        "-append", "kamome.rescue=1 kamome.desktop=1", "-kernel", str(args.kernel),
        "-device", f"loader,file={args.archive},addr=0xc0000000,force-raw=on",
    ], b"kamome> ", args.timeout)
    try:
        boot = guest.expect()
        require("Kamome 0.5" in boot, "expected Kamome 0.5")
        require("SELFTEST PASS" in boot, "kernel boot selftests failed")
        baseline_pages = used_pages(guest.command("vm"))
        baseline_heap = free_bytes(guest.command("mem"))
        for cycle in range(args.cycles):
            output = guest.command("run /bin/dynamic-test", timeout=args.timeout)
            require("DYNAMIC FAIL" not in output, f"Dynamic runtime test failed: {output!r}")
            require("USER FAULT" not in output and "OOM:" not in output,
                    f"dynamic runtime had an unexpected fault or OOM: {output!r}")
            for marker in MARKERS:
                require(marker in output.splitlines(), f"missing marker {marker!r}: {output!r}")
            require(re.search(r"process \d+ exited status=0", output) is not None,
                    "Dynamic runtime test did not exit successfully")
            guest.command("sleep 20")
            require(used_pages(guest.command("vm")) == baseline_pages,
                    "Dynamic runtime test leaked an address space, stack or mapped page")
            require(free_bytes(guest.command("mem")) == baseline_heap,
                    "Dynamic runtime test leaked kernel stacks, task/process records or signal state")
            processes = guest.command("processes")
            require(re.search(r"(?m)^\d+ \d+ (?:live|stopped|zombie) ", processes) is None,
                    "Dynamic runtime test left a task, process or zombie behind")
            print(f"PASS dynamic musl, shared libraries, thread TLS and exact resource recovery, cycle {cycle+1}", flush=True)
        guest.send(b"shutdown\n")
        require(guest.wait_exit() == 0, "QEMU poweroff failed")
        print("ALL DYNAMIC TESTS PASSED", flush=True)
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
