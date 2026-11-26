#!/usr/bin/env python3
"""Verify real virtio scanout pixels and evdev input through QEMU's QMP and UART.

The EL0 fixture writes shared framebuffer RAM. QMP captures the resulting GPU
display and injects actual key/mouse events into virtio input devices; no host
image renderer or guest-side event injection participates in this gate.
"""
from __future__ import annotations

import argparse
import json
import os
from pathlib import Path
import re
import select
import shutil
import sys
import tempfile
import time

from test_dynamic import used_pages
from test_qemu import SerialGuest, TestFailure, free_bytes, normalized, require


ROOT = Path(__file__).resolve().parent.parent
MARKERS = (
    "PASS GRAPHICS framebuffer ABI, real shared pixels, fork, close and mapping permissions",
    "PASS GRAPHICS evdev identity, capabilities, epoll, independent opens and shared dup cursor",
    "PASS GRAPHICS exclusive input grab, ownership checks and automatic final-close release",
    "PASS GRAPHICS real relative mouse movement, button events and current input state",
    "GRAPHICS TESTS PASSED",
)


class QMP:
    @staticmethod
    def create_pipe(path: Path) -> None:
        # A QEMU pipe chardev uses ordinary filesystem FIFOs, so the test does
        # not require any local or network socket permission.
        os.mkfifo(str(path) + ".in", 0o600)
        os.mkfifo(str(path) + ".out", 0o600)

    def __init__(self, path: Path, guest: SerialGuest, timeout: float):
        self.input_fd = os.open(str(path) + ".in", os.O_RDWR | os.O_NONBLOCK)
        self.output_fd = os.open(str(path) + ".out", os.O_RDWR | os.O_NONBLOCK)
        self.buffer = bytearray()
        self.sequence = 0
        self.timeout = timeout
        self.guest = guest
        try:
            greeting = self.read(time.monotonic() + timeout)
            require("QMP" in greeting, "missing actual QMP greeting")
            self.execute("qmp_capabilities")
        except BaseException:
            self.close()
            raise

    def read(self, deadline: float) -> dict:
        while b"\n" not in self.buffer:
            remaining = deadline - time.monotonic()
            require(remaining > 0, "QMP response timed out")
            require(self.guest.process.poll() is None, "QEMU exited before its QMP reply")
            readable, _, _ = select.select([self.output_fd], [], [], min(remaining, 0.25))
            if not readable:
                self.guest.receive(0)
                continue
            chunk = os.read(self.output_fd, 65536)
            require(bool(chunk), "QEMU closed QMP before replying")
            self.buffer.extend(chunk)
        end = self.buffer.index(b"\n") + 1
        line = bytes(self.buffer[:end])
        del self.buffer[:end]
        result = json.loads(line)
        require(isinstance(result, dict), "invalid QMP reply")
        return result

    def execute(self, command: str, arguments: dict | None = None):
        self.sequence += 1
        request = {"execute": command, "id": self.sequence}
        if arguments is not None:
            request["arguments"] = arguments
        deadline = time.monotonic() + self.timeout
        payload = json.dumps(request).encode("ascii") + b"\n"
        offset = 0
        while offset < len(payload):
            remaining = deadline - time.monotonic()
            require(remaining > 0 and self.guest.process.poll() is None, "QMP command write timed out")
            _, writable, _ = select.select([], [self.input_fd], [], min(remaining, 0.25))
            if writable:
                offset += os.write(self.input_fd, payload[offset:])
        while True:
            result = self.read(deadline)
            if "event" in result:
                continue
            require(result.get("id") == self.sequence, "QMP returned an unrelated command reply")
            require("error" not in result, f"QMP {command} failed: {result!r}")
            require("return" in result, f"QMP {command} did not return a result")
            return result["return"]

    def key(self, code: str, down: bool) -> None:
        self.execute("input-send-event", {"events": [
            {"type": "key", "data": {"down": down, "key": {"type": "qcode", "data": code}}}
        ]})

    def close(self) -> None:
        os.close(self.input_fd)
        os.close(self.output_fd)


def pixels(path: Path) -> tuple[int, int, bytes]:
    data = path.read_bytes()
    position = 0
    fields = []
    while len(fields) < 4:
        while position < len(data) and data[position] in b" \t\r\n":
            position += 1
        if position < len(data) and data[position] == ord("#"):
            position = data.index(b"\n", position) + 1
            continue
        end = position
        while end < len(data) and data[end] not in b" \t\r\n":
            end += 1
        fields.append(data[position:end])
        position = end
    require(fields[0] == b"P6" and fields[3] == b"255", "QMP did not produce a binary RGB PPM")
    require(position < len(data) and data[position] in b" \t\r\n", "invalid PPM header separator")
    position += 2 if data[position:position+2] == b"\r\n" else 1
    width, height = int(fields[1]), int(fields[2])
    rgb = data[position:]
    require(len(rgb) == width * height * 3, "incomplete QMP framebuffer screenshot")
    return width, height, rgb


def require_scanout(qmp: QMP, guest: SerialGuest, destination: Path) -> None:
    destination.parent.mkdir(parents=True, exist_ok=True)
    deadline = time.monotonic() + 5.0
    expected = ((bytes((224, 64, 64)) * 512 + bytes((64, 192, 96)) * 512) * 384
                + (bytes((64, 112, 224)) * 512 + bytes((224, 192, 64)) * 512) * 384)
    last_size = None
    while time.monotonic() < deadline:
        qmp.execute("screendump", {"filename": str(destination.resolve())})
        width, height, rgb = pixels(destination)
        last_size = (width, height)
        if last_size == (1024, 768) and rgb == expected:
            print("PASS all 786432 QMP scanout pixels match the EL0 mmap-written colors", flush=True)
            return
        guest.receive(0.05)
    raise TestFailure(f"real GPU scanout did not match the framebuffer pattern; last dimensions {last_size}")


def run_fixture(guest: SerialGuest, qmp: QMP, screenshot: Path) -> None:
    start = len(guest.transcript)
    guest.send(b"run /bin/graphics-test\n")
    guest.expect(b"GRAPHICS KEY A DOWN READY")
    require_scanout(qmp, guest, screenshot)
    qmp.key("a", True)
    for key, down, marker in (
        ("a", False, "GRAPHICS KEY A UP READY"),
        ("b", True, "GRAPHICS KEY B DOWN READY"),
        ("b", False, "GRAPHICS KEY B UP READY"),
        ("c", True, "GRAPHICS KEY C DOWN READY"),
        ("c", False, "GRAPHICS KEY C UP READY"),
    ):
        guest.expect(marker.encode("ascii"))
        qmp.key(key, down)
    guest.expect(b"GRAPHICS MOUSE DOWN READY")
    qmp.execute("input-send-event", {"events": [
        {"type": "rel", "data": {"axis": "x", "value": 37}},
        {"type": "rel", "data": {"axis": "y", "value": 19}},
        {"type": "btn", "data": {"down": True, "button": "left"}},
    ]})
    guest.expect(b"GRAPHICS MOUSE UP READY")
    qmp.execute("input-send-event", {"events": [
        {"type": "btn", "data": {"down": False, "button": "left"}},
    ]})
    guest.expect()
    output = normalized(bytes(guest.transcript[start:]))
    require("GRAPHICS FAIL" not in output, f"EL0 graphics assertion failed: {output[-2000:]}")
    for marker in MARKERS:
        require(marker in output.splitlines(), f"missing graphics marker {marker!r}")
    require(re.search(r"process \d+ exited status=0", output) is not None,
            "graphics fixture did not exit successfully")


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("kernel", nargs="?", type=Path, default=ROOT / "build/kernel.elf")
    parser.add_argument("--archive", type=Path, default=ROOT / "build/desktop/runtime.kar",
                        help="boot archive containing /bin/graphics-test")
    parser.add_argument("--qemu", default=os.environ.get("QEMU", "qemu-system-aarch64"))
    parser.add_argument("--timeout", type=float, default=60.0)
    parser.add_argument("--cycles", type=int, default=2)
    parser.add_argument("--log", type=Path, default=ROOT / "build/graphics-uart.log")
    parser.add_argument("--screenshot", type=Path, default=ROOT / "build/graphics-screen.ppm")
    args = parser.parse_args()
    require(args.cycles >= 1 and args.timeout > 0, "cycles and timeout must be positive")
    require(args.kernel.is_file(), f"missing kernel: {args.kernel}")
    require(args.archive.is_file(), f"missing graphics boot archive: {args.archive}")
    qemu_path = shutil.which(args.qemu)
    require(qemu_path is not None, f"QEMU executable not found: {args.qemu}")
    with tempfile.TemporaryDirectory(prefix="kamome-qmp-") as temporary:
        pipe_path = Path(temporary) / "qmp"
        QMP.create_pipe(pipe_path)
        guest = SerialGuest([
            qemu_path, "-machine", "virt,secure=off,virtualization=off,gic-version=2",
            "-cpu", "cortex-a53", "-m", "3072M", "-smp", "1", "-display", "none",
            "-monitor", "none", "-serial", "stdio", "-nic", "none",
            "-qmp", f"pipe:{pipe_path}",
            "-global", "virtio-mmio.force-legacy=false", "-device", "virtio-rng-device",
            "-device", "virtio-gpu-device", "-device", "virtio-keyboard-device", "-device", "virtio-mouse-device",
            "-append", "kamome.rescue=1 kamome.desktop=1", "-kernel", str(args.kernel.resolve()),
            "-device", f"loader,file={args.archive.resolve()},addr=0xc0000000,force-raw=on",
        ], b"kamome> ", args.timeout)
        qmp = None
        try:
            qmp = QMP(pipe_path, guest, args.timeout)
            boot = guest.expect()
            require("Kamome 0.5" in boot and "SELFTEST PASS" in boot, "kernel boot selftests failed")
            require("Graphics: virtio-gpu 2D 1024x768 XRGB8888" in boot,
                    "real virtio-gpu scanout did not initialize")
            require("Input: virtio event devices=2" in boot, "real keyboard and mouse did not initialize")
            baseline_pages = used_pages(guest.command("vm"))
            baseline_heap = free_bytes(guest.command("mem"))
            for cycle in range(args.cycles):
                run_fixture(guest, qmp, args.screenshot)
                guest.command("sleep 20")
                require(used_pages(guest.command("vm")) == baseline_pages,
                        "graphics fixture leaked mapped pages, stacks or an address space")
                require(free_bytes(guest.command("mem")) == baseline_heap,
                        "graphics fixture leaked kernel allocations or file/mount leases")
                require(re.search(r"(?m)^\d+ \d+ (?:live|stopped|zombie) ", guest.command("processes")) is None,
                        "graphics fixture left a live process or zombie")
                print(f"PASS actual framebuffer/evdev and exact resource recovery, cycle {cycle+1}", flush=True)
            guest.send(b"shutdown\n")
            require(guest.wait_exit() == 0, "QEMU poweroff failed")
            events = [line for line in normalized(bytes(guest.transcript)).splitlines()
                      if re.match(r"^(?:USER FAULT\b|OOM:|(?:KERNEL )?PANIC\b|KERNEL EXCEPTION\b)", line, re.I)]
            require(not events, f"unexpected kernel events in final UART: {events!r}")
            print("ALL GRAPHICS TESTS PASSED", flush=True)
            return 0
        finally:
            if qmp is not None:
                qmp.close()
            guest.close()
            args.log.parent.mkdir(parents=True, exist_ok=True)
            args.log.write_text(normalized(bytes(guest.transcript)), encoding="utf-8")


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (TestFailure, OSError, ValueError) as error:
        print(f"FAIL: {error}", file=sys.stderr)
        sys.exit(1)
