#!/usr/bin/env python3
"""Run the embedded Docker scripts from the normal Kamome PID 1 console.

This gate uses the actual guest shell, embedded configuration and offline image.
It requires the complete container smoke, a waited daemon shutdown and PID 1
poweroff, then checks the entire UART transcript for kernel faults or OOM.
"""
from __future__ import annotations

import argparse
import json
import os
from pathlib import Path
import re
import shutil
import sys
import time

from test_docker import checked, shell
from test_qemu import SerialGuest, TestFailure, normalized, require


ROOT = Path(__file__).resolve().parent.parent
DAEMON_LOG = "/tmp/docker-init-dockerd.log"
SMOKE_MARKER = "KAMOME_DOCKER_BOUNDED_SMOKE_PASSED"


def kernel_events(transcript: str) -> list[str]:
    return [line for line in transcript.splitlines()
            if re.match(r"^(?:USER FAULT\b|OOM:|(?:KERNEL )?PANIC\b|KERNEL EXCEPTION\b)",
                        line, re.IGNORECASE)]


def require_init(guest: SerialGuest) -> None:
    status = checked(guest, "/bin/initctl status", "contact real PID 1 control socket")
    require(re.search(r"^INIT pid=1 reaped=\d+ adopted=\d+ state=running$", status, re.M) is not None,
            "initctl did not report a running PID 1: " + status[-2000:])
    require(re.search(r"^startup done pid=0 starts=\d+ status=0$", status, re.M) is not None,
            "normal init startup service did not complete: " + status[-2000:])
    console = re.search(r"^console running pid=(\d+) starts=\d+ status=\d+$", status, re.M)
    require(console is not None and int(console.group(1)) > 1,
            "the interactive console is not a running init child: " + status[-2000:])


def await_engine(guest: SerialGuest, timeout: float) -> dict:
    deadline = time.monotonic() + timeout
    last_output = ""
    attempts = 0
    while time.monotonic() < deadline:
        status, last_output = shell(guest,
            "/bin/docker -H unix:///run/docker.sock info --format '{{json .}}'")
        if status == 0:
            for line in last_output.splitlines():
                try:
                    info = json.loads(line)
                except json.JSONDecodeError:
                    continue
                if isinstance(info, dict) and "ServerVersion" in info:
                    require(info.get("ServerVersion") == "29.10.1",
                            "the Engine API did not identify the pinned Docker version")
                    require(info.get("Driver") == "vfs" and info.get("CgroupDriver") == "cgroupfs"
                            and info.get("CgroupVersion") == "1",
                            "the embedded start script did not use its required storage/cgroup profile")
                    return info
        alive, _ = shell(guest, 'kill -0 "$docker_init_pid" 2>/dev/null')
        require(alive == 0, "the embedded Docker start script exited before Engine readiness: " + last_output[-3000:])
        checked(guest, "sleep 1", "wait for the actual Engine API")
        attempts += 1
        if attempts % 5 == 0:
            print("Waiting for the embedded start script's real Docker Engine API...", flush=True)
    raise TestFailure("the actual Engine API did not become ready: " + last_output[-3000:])


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("kernel", nargs="?", type=Path, default=ROOT / "build/kernel.elf")
    parser.add_argument("--qemu", default=os.environ.get("QEMU", "qemu-system-aarch64"))
    parser.add_argument("--timeout", type=float, default=180.0)
    parser.add_argument("--log", type=Path, default=ROOT / "build/docker-init-uart.log")
    args = parser.parse_args()
    guest: SerialGuest | None = None
    daemon_started = False
    result = 1
    phase = "boot"
    try:
        require(args.timeout > 0, "--timeout must be positive")
        require(args.kernel.is_file(), f"kernel missing: {args.kernel}")
        qemu = shutil.which(args.qemu)
        require(qemu is not None, "QEMU is missing")
        # No rescue boot parameter: the real PID 1 starts the console session.
        guest = SerialGuest([
            qemu, "-machine", "virt,secure=off,virtualization=off,gic-version=2",
            "-cpu", "cortex-a53", "-m", "2048M", "-smp", "1", "-display", "none",
            "-monitor", "none", "-serial", "stdio", "-nic", "none",
            "-global", "virtio-mmio.force-legacy=false", "-device", "virtio-rng-device",
            "-kernel", str(args.kernel.resolve()),
        ], b"/ # ", args.timeout)
        boot = guest.expect()
        require("Kamome 0.5" in boot and "SELFTEST PASS" in boot and "Kamome init: PID 1" in boot,
                "normal Kamome boot did not reach its actual init and console")
        phase = "init-control"
        require_init(guest)
        print("PASS normal boot, real PID 1 control socket and supervised console", flush=True)

        phase = "embedded-start"
        checked(guest,
            '/bin/sh /share/docker/start.sh >' + DAEMON_LOG + ' 2>&1 & '
            'docker_init_pid=$!; test "$docker_init_pid" -gt 1 && kill -0 "$docker_init_pid"',
            "start the exact embedded Docker script in the background")
        daemon_started = True
        phase = "engine-api"
        await_engine(guest, args.timeout)
        print("PASS embedded /share/docker/start.sh serves the real pinned Engine API", flush=True)

        phase = "embedded-smoke"
        output = checked(guest, "/bin/sh /share/docker/smoke.sh", "run the exact embedded Docker smoke script")
        require(SMOKE_MARKER in output.splitlines(),
                "embedded smoke exited without its complete acceptance marker: " + output[-5000:])
        print("PASS embedded Docker smoke script, final acceptance marker and exit status zero", flush=True)

        phase = "daemon-shutdown"
        checked(guest, 'kill -TERM "$docker_init_pid" && wait "$docker_init_pid"',
                "terminate and wait for the real background daemon")
        daemon_started = False
        checked(guest, '! kill -0 "$docker_init_pid" 2>/dev/null',
                "the waited daemon has no remaining process")
        checked(guest, "cat " + DAEMON_LOG, "capture the complete daemon shutdown log")
        require_init(guest)
        print("PASS real Docker daemon termination, successful wait and surviving PID 1", flush=True)

        phase = "init-poweroff"
        guest.send(b"/bin/initctl poweroff\n")
        require(guest.wait_exit() == 0, "PID 1 poweroff did not terminate QEMU successfully")
        result = 0
    except (TestFailure, OSError, ValueError) as error:
        print(f"FAIL Docker normal-init {phase}: {error}", file=sys.stderr, flush=True)
        if guest is not None:
            print(normalized(bytes(guest.transcript[-12000:])), file=sys.stderr)
    finally:
        if guest is not None:
            if result != 0 and guest.process.poll() is None:
                # Failure cleanup cannot turn a failed acceptance into a pass.
                try:
                    if daemon_started:
                        guest.command('kill -TERM "$docker_init_pid" 2>/dev/null; wait "$docker_init_pid"',
                                      timeout=min(args.timeout, 20.0))
                    guest.command("cat " + DAEMON_LOG, timeout=min(args.timeout, 10.0))
                except (TestFailure, OSError):
                    pass
            guest.close()
            transcript = normalized(bytes(guest.transcript))
            args.log.parent.mkdir(parents=True, exist_ok=True)
            args.log.write_text(transcript, encoding="utf-8")
            events = kernel_events(transcript)
            if events:
                result = 1
                print("FAIL kernel faults or OOM in complete Docker normal-init UART:\n"
                      + "\n".join(events), file=sys.stderr, flush=True)
    if result == 0:
        print("PASS PID 1 poweroff, QEMU exit zero and clean complete UART", flush=True)
        print("ALL DOCKER NORMAL INIT TESTS PASSED", flush=True)
    return result


if __name__ == "__main__":
    raise SystemExit(main())
