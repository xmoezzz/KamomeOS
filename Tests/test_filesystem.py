#!/usr/bin/env python3
"""Exercise filesystem isolation, shared FDs and real preallocation through EL0 syscalls."""
from __future__ import annotations

import argparse
import os
from pathlib import Path
import re
import shutil
import sys

from test_qemu import SerialGuest, TestFailure, free_bytes, normalized, require

MARKERS = (
    "PASS FILESYSTEM thread-local cwd, umask and mounts with shared descriptors",
    "PASS FILESYSTEM initial bind inherits source flags and remount changes only alias attributes",
    "PASS FILESYSTEM symlinks, O_PATH, nofollow, hard links and bounded loops",
    "PASS FILESYSTEM fallocate mode0 and KEEP_SIZE preserve bytes, offsets, shared aliases and fork visibility",
    "PASS FILESYSTEM fallocate Linux errors leave size, blocks, data, mode and offset unchanged",
    "PASS FILESYSTEM fallocate reservations survive growth and release on same-EOF or shrinking truncate",
    "PASS FILESYSTEM fallocate read-only mounts, bounded errors and real tmpfs reservation quota recovery",
    "FILESYSTEM TESTS PASSED",
)


def used_pages(output: str) -> int:
    match = re.search(r"\bused_pages=(\d+)", output)
    require(match is not None, f"missing page accounting: {output!r}")
    return int(match.group(1))


def run_profile(args: argparse.Namespace, qemu: str, archive: Path | None, logs: list[str]) -> None:
    profile = "desktop" if archive is not None else "normal"
    command = [
        qemu, "-machine", "virt,secure=off,virtualization=off,gic-version=2",
        "-cpu", "cortex-a53", "-m", "3072M" if archive else "2048M", "-smp", "1", "-display", "none",
        "-monitor", "none", "-serial", "stdio", "-nic", "none",
        "-global", "virtio-mmio.force-legacy=false", "-device", "virtio-rng-device",
        "-append", "kamome.rescue=1 kamome.desktop=1" if archive else "kamome.rescue=1",
        "-kernel", str(args.kernel),
    ]
    if archive is not None:
        command += ["-device", f"loader,file={archive.resolve()},addr=0xc0000000,force-raw=on"]
    guest = SerialGuest(command, b"kamome> ", args.timeout)
    try:
        boot = guest.expect()
        require("Kamome 0.5" in boot, "expected Kamome 0.5")
        require("SELFTEST PASS" in boot, "kernel boot selftests failed")
        if archive is not None:
            require("Desktop archive: installed " in boot, "actual desktop archive did not install")
        baseline_pages = used_pages(guest.command("vm"))
        baseline_heap = free_bytes(guest.command("mem"))
        for cycle in range(args.cycles):
            output = guest.command("run /bin/filesystem-test", timeout=args.timeout)
            require("FILESYSTEM FAIL" not in output, f"Filesystem test failed: {output!r}")
            for marker in MARKERS:
                require(marker in output.splitlines(), f"missing marker {marker!r}: {output!r}")
            highest = 255 if archive is not None else 63
            capacity_marker = f"PASS FILESYSTEM descriptor {highest}, full-width poll/select/epoll and atomic EMFILE recovery"
            require(capacity_marker in output.splitlines(), f"missing actual {profile} FD capacity result")
            if archive is not None:
                require("PASS FILESYSTEM four select words survive a blocked wake and fork retains high descriptors"
                        in output.splitlines(), "desktop multiword pselect or fork did not pass")
            require(re.search(r"process \d+ exited status=0", output) is not None,
                    "Filesystem test did not exit successfully")
            guest.command("sleep 20")
            require(used_pages(guest.command("vm")) == baseline_pages,
                    "Filesystem test leaked an address space, stack or mapped page")
            require(free_bytes(guest.command("mem")) == baseline_heap,
                    "Filesystem test leaked kernel stacks, task/process records or signal state")
            processes = guest.command("processes")
            require(re.search(r"(?m)^\d+ \d+ (?:live|stopped|zombie) ", processes) is None,
                    "Filesystem test left a task, process or zombie behind")
            print(f"PASS FS context sharing, descriptor capacity and exact resource recovery, profile={profile} cycle={cycle+1}", flush=True)
        guest.send(b"shutdown\n")
        require(guest.wait_exit() == 0, "QEMU poweroff failed")
    finally:
        guest.close()
        logs.append(f"FILESYSTEM PROFILE {profile}\n" + normalized(bytes(guest.transcript)))


def main() -> int:
    root = Path(__file__).resolve().parent.parent
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("kernel", nargs="?", type=Path, default=root / "build/kernel.elf")
    parser.add_argument("--qemu", default=os.environ.get("QEMU", "qemu-system-aarch64"))
    parser.add_argument("--timeout", type=float, default=60.0)
    parser.add_argument("--cycles", type=int, default=2)
    parser.add_argument("--archive", type=Path, help="also verify the real desktop FD profile with this boot archive")
    parser.add_argument("--log", type=Path, default=root / "build/filesystem-uart.log")
    args = parser.parse_args()
    require(args.cycles >= 1, "--cycles must be positive")
    require(args.kernel.is_file(), f"missing kernel: {args.kernel}")
    if args.archive is not None:
        require(args.archive.is_file(), f"missing desktop archive: {args.archive}")
        require("," not in str(args.archive.resolve()), "QEMU loader archive path cannot contain a comma")
    qemu = shutil.which(args.qemu)
    require(qemu is not None, f"QEMU executable not found: {args.qemu}")
    logs: list[str] = []
    try:
        run_profile(args, qemu, None, logs)
        if args.archive is not None:
            run_profile(args, qemu, args.archive, logs)
        print("ALL FILESYSTEM TESTS PASSED", flush=True)
        return 0
    finally:
        args.log.parent.mkdir(parents=True, exist_ok=True)
        args.log.write_text("\n".join(logs), encoding="utf-8")


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (TestFailure, OSError) as error:
        print(f"FAIL: {error}", file=sys.stderr)
        sys.exit(1)
