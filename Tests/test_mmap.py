#!/usr/bin/env python3
"""Exercise actual shared/file-backed mappings, sealing, faults and physical OOM in QEMU."""
from __future__ import annotations

import argparse
import os
from pathlib import Path
import re
import shutil
import sys

from test_qemu import SerialGuest, TestFailure, free_bytes, normalized, require
from test_desktop import marker_text, unexpected_kernel_events

MARKERS = (
    "PASS MMAP expanded privileged RAM rejects fixed mapping, protection changes and real EL0 reads",
    "PASS MMAP EL0 CTR cache synchronization and rewritten RX code; EL1 control stays privileged",
    "PASS MMAP demand faults preserve TLS and data with timer preemption and real signal delivery during a syscall-free loop",
    "PASS MMAP memfd read/write coherence, private isolation, shared fork, partial unmap and last-close lifetime",
    "PASS MMAP mremap shared memfd and regular files, blocked growth and real movement, closed-FD aliases, fork, shrink/regrowth and atomic unsupported failures",
    "PASS MMAP anonymous shared fork and SCM_RIGHTS mapping across independent process address spaces",
    "PASS MMAP 16875624-byte shared anonymous zero pages, fork visibility, partial unmap and replacement lifetime",
    "PASS MMAP SIGBUS siginfo/FAR, truncate revocation in every root, tail zeroing and coherent regrowth",
    "PASS MMAP all five seals, future-write grandfathering, private copies and hardware readonly protection",
    "PASS MMAP shared futex aliases and FUTEX_PRIVATE virtual-address/address-space isolation",
    "PASS MMAP per-process OOM protection and original adjustment restoration",
    "PASS MMAP physical OOM rollback for mmap, memfd growth and fork, followed by successful reuse",
    "PASS MMAP mremap physical OOM preserves source bytes, file length and exact free-memory accounting",
    "PASS MMAP unsupported flags, size/offset validation and regular-file rejection",
    "MMAP TESTS PASSED",
)
ARCHIVE_MARKERS = (
    "PASS MMAP archive window endpoints reject fixed mapping, protection changes and real EL0 reads",
    "MMAP ARCHIVE BOUNDARY TESTS PASSED",
)


def used_pages(output: str) -> int:
    match = re.search(r"\bused_pages=(\d+)", output)
    require(match is not None, f"missing page accounting: {output!r}")
    return int(match.group(1))


def archive_boundary_result(output: str) -> None:
    output = marker_text(output)
    require("MMAP FAIL" not in output, f"archive boundary fixture failed: {output!r}")
    for marker in ARCHIVE_MARKERS:
        require(marker in output.splitlines(), f"missing archive marker {marker!r}: {output!r}")
    expected = [(int(pid), int(address, 16)) for pid, address in re.findall(
        r"^MMAP ARCHIVE EXPECT_FAULT pid=(\d+) address=(0x[0-9a-f]+)\s*$", output, re.M)]
    require(len(expected) == 2 and len({pid for pid, _ in expected}) == 2
            and all(pid > 0 for pid, _ in expected)
            and {address for _, address in expected} == {0xc0000000, 0xfffff000},
            "archive fixture did not identify two distinct real faulting children")
    events = unexpected_kernel_events(output)
    require(len(events) == 2, f"expected exactly two archive permission faults, observed {events!r}")
    actual = []
    for event in events:
        fault = re.match(r"^USER FAULT pid=(\d+) ESR=(0x[0-9a-f]+) FAR=(0x[0-9a-f]+)\b", event)
        require(fault is not None, "unexpected kernel event in archive isolation mode: " + event)
        pid, syndrome, address = (int(fault.group(1)), int(fault.group(2), 16), int(fault.group(3), 16))
        require((syndrome >> 26) & 63 == 0x24 and syndrome & 64 == 0
                and syndrome & 63 in (0x0d, 0x0e, 0x0f),
                "archive access did not produce a real lower-EL read permission fault: " + event)
        actual.append((pid, address))
    require(sorted(actual) == sorted(expected),
            f"archive faults differ from the explicit child PID/address pairs: {actual!r} != {expected!r}")
    require(re.search(r"process \d+ exited status=0\b", output) is not None,
            "archive boundary fixture did not exit successfully")


def recovered(guest: SerialGuest, baseline_pages: int, baseline_heap: int, label: str) -> None:
    guest.command("sleep 20")
    require(used_pages(guest.command("vm")) == baseline_pages,
            label + " leaked an address space, stack or mapped page")
    require(free_bytes(guest.command("mem")) == baseline_heap,
            label + " leaked kernel stacks, task/process records or signal state")
    processes = guest.command("processes")
    require(re.search(r"(?m)^\d+ \d+ (?:live|stopped|zombie) ", processes) is None,
            label + " left a task, process or zombie behind")


def main() -> int:
    root = Path(__file__).resolve().parent.parent
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("kernel", nargs="?", type=Path, default=root / "build/kernel.elf")
    parser.add_argument("--archive", type=Path,
                        help="also test real EL0 exclusion of the optional desktop archive window")
    parser.add_argument("--qemu", default=os.environ.get("QEMU", "qemu-system-aarch64"))
    parser.add_argument("--timeout", type=float, default=60.0)
    parser.add_argument("--cycles", type=int, default=2)
    parser.add_argument("--log", type=Path, default=root / "build/mmap-uart.log")
    args = parser.parse_args()
    require(args.cycles >= 1, "--cycles must be positive")
    require(args.kernel.is_file(), f"missing kernel: {args.kernel}")
    if args.archive is not None:
        require(args.archive.is_file(), f"missing desktop archive: {args.archive}")
        require("," not in str(args.archive.resolve()), "QEMU loader archive path cannot contain a comma")
    qemu = shutil.which(args.qemu)
    require(qemu is not None, f"QEMU executable not found: {args.qemu}")
    command = [
        qemu, "-machine", "virt,secure=off,virtualization=off,gic-version=2",
        "-cpu", "cortex-a53", "-m", "3072M" if args.archive else "2048M", "-smp", "1", "-display", "none",
        "-monitor", "none", "-serial", "stdio", "-nic", "none",
        "-global", "virtio-mmio.force-legacy=false", "-device", "virtio-rng-device",
        "-append", "kamome.rescue=1 kamome.desktop=1" if args.archive else "kamome.rescue=1",
        "-kernel", str(args.kernel),
    ]
    if args.archive is not None:
        command += ["-device", f"loader,file={args.archive.resolve()},addr=0xc0000000,force-raw=on"]
    guest = SerialGuest(command, b"kamome> ", args.timeout)
    try:
        boot = guest.expect()
        require("Kamome 0.5" in boot, "expected Kamome 0.5")
        require("SELFTEST PASS" in boot, "kernel boot selftests failed")
        if args.archive is not None:
            require("Desktop archive: installed " in boot, "actual desktop archive did not install")
        baseline_pages = used_pages(guest.command("vm"))
        baseline_heap = free_bytes(guest.command("mem"))
        for cycle in range(args.cycles):
            output = guest.command("run /bin/mmap-test", timeout=args.timeout)
            require("MMAP FAIL" not in output, f"mmap test failed: {output!r}")
            for marker in MARKERS:
                require(marker in output.splitlines(), f"missing marker {marker!r}: {output!r}")
            require(re.search(r"process \d+ exited status=0", output) is not None,
                    "mmap test did not exit successfully")
            recovered(guest, baseline_pages, baseline_heap, "mmap test")
            print(f"PASS shared mappings, seals, faults, OOM rollback and exact resource recovery, cycle {cycle+1}", flush=True)
            if args.archive is not None:
                output = guest.command("run /bin/mmap-test --archive-boundary", timeout=args.timeout)
                archive_boundary_result(output)
                recovered(guest, baseline_pages, baseline_heap, "archive boundary test")
                print(f"PASS archive endpoints, exact permission faults and resource recovery, cycle {cycle+1}", flush=True)
        guest.send(b"shutdown\n")
        require(guest.wait_exit() == 0, "QEMU poweroff failed")
        print("ALL MMAP TESTS PASSED", flush=True)
        return 0
    finally:
        guest.close()
        args.log.parent.mkdir(parents=True, exist_ok=True)
        uart = normalized(bytes(guest.transcript))
        args.log.write_text(uart, encoding="utf-8")
        # This gate intentionally exercises handled and fatal user faults. It
        # never treats an OOM victim or a kernel panic/exception as expected.
        unexpected = [event for event in unexpected_kernel_events(uart) if not event.startswith("USER FAULT ")]
        require(not unexpected, f"unexpected kernel diagnostics in complete mmap UART: {unexpected!r}")


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (TestFailure, OSError) as error:
        print(f"FAIL: {error}", file=sys.stderr)
        sys.exit(1)
