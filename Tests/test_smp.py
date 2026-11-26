#!/usr/bin/env python3
"""Boot Kamome with four vCPUs and prove work actually executes on >1 CPU."""
from __future__ import annotations
import argparse, os, re, shlex, shutil
from pathlib import Path
from test_qemu import SerialGuest, TestFailure, normalized, require


def parse_smp(text: str) -> tuple[int, int]:
    match = re.search(r"PASS SMP: online=(\d+) worker_cpu_mask=(?:0x)?([0-9a-fA-F]+)", text)
    require(match is not None, f"missing SMP worker report: {text!r}")
    return int(match.group(1)), int(match.group(2), 16)


def main() -> int:
    root = Path(__file__).resolve().parent.parent
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("elf", nargs="?", type=Path, default=root / "build/kernel.elf")
    parser.add_argument("--qemu", default=os.environ.get("QEMU", "qemu-system-aarch64"))
    parser.add_argument("--timeout", type=float, default=30.0)
    parser.add_argument("--log", type=Path, default=root / "build/smp-uart.log")
    args = parser.parse_args()
    qemu = shutil.which(args.qemu)
    require(qemu is not None, f"QEMU executable not found: {args.qemu}")
    require(args.elf.is_file(), f"ELF does not exist: {args.elf}")
    command = [
        qemu, "-machine", "virt,secure=off,virtualization=off,gic-version=2",
        "-accel", "tcg,thread=multi", "-cpu", "cortex-a53",
        "-m", "2048M", "-smp", "4", "-display", "none", "-monitor", "none",
        "-serial", "stdio", "-nic", "none", "-global", "virtio-mmio.force-legacy=false",
        "-device", "virtio-rng-device", "-kernel", str(args.elf.resolve()),
        "-append", "kamome.rescue=1",
    ]
    print("QEMU:", shlex.join(command), flush=True)
    guest = SerialGuest(command, b"kamome> ", args.timeout)
    try:
        boot = guest.expect(timeout=args.timeout)
        require("SMP: 4 CPU(s) online" in boot, "not all four virtual CPUs came online")
        online, mask = parse_smp(boot)
        require(online == 4, f"kernel reported only {online} online CPUs")
        require(bin(mask).count("1") >= 2, f"workers never executed on multiple CPUs: mask={mask:#x}")
        check = guest.command("threadtest", timeout=args.timeout)
        online2, mask2 = parse_smp(check)
        require(online2 == 4 and bin(mask2).count("1") >= 2, "repeat SMP scheduling check failed")
        guest.send(b"shutdown\n")
        require(guest.wait_exit(timeout=args.timeout) == 0, "SMP guest did not power off cleanly")
        print(f"ALL SMP TESTS PASSED online={online2} mask={mask2:#x}", flush=True)
        return 0
    except (TestFailure, OSError) as exc:
        print(f"FAIL {exc}", flush=True)
        print(normalized(bytes(guest.transcript[-6000:])), flush=True)
        return 1
    finally:
        args.log.parent.mkdir(parents=True, exist_ok=True)
        args.log.write_bytes(bytes(guest.transcript))
        guest.close()


if __name__ == "__main__":
    raise SystemExit(main())
