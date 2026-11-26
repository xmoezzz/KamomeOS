#!/usr/bin/env python3
"""Run real dynamically linked Qt, inspect GPU scanout, and inject real input.

This is the Qt prerequisite gate for a desktop port. Passing it does not mean
that KWin or Plasma has been ported. QEMU runs the Swift kernel at EL1 and the
unmodified upstream Qt libraries at EL0; no Linux guest or host Qt participates.
"""
from __future__ import annotations

import argparse
from collections import Counter
import os
from pathlib import Path
import re
import shutil
import sys
import tempfile
import time

from test_graphics import QMP, pixels
from test_qemu import SerialGuest, TestFailure, normalized, require

ROOT = Path(__file__).resolve().parent.parent


def marker_text(value: str) -> str:
    # LinuxFB restores the real terminal with CSI sequences and a NUL directly
    # before the next wrapper line. Remove only these terminal controls for
    # anchored semantic parsing; the live/final UART artifacts retain them.
    return re.sub(r"\x1b\[[0-?]*[ -/]*[@-~]", "", value).replace("\x00", "")


def unexpected_kernel_events(value: str) -> list[str]:
    # Kernel diagnostics can interrupt an echoed UART command without first
    # starting a new line. Recognize their structured payload in that case;
    # retain the existing broad check for ordinary line-start diagnostics.
    anchored = re.compile(r"^(?:USER FAULT\b|OOM:|(?:KERNEL )?PANIC\b|KERNEL EXCEPTION\b)", re.I)
    embedded = re.compile(
        r"(?:USER FAULT pid=\d+ ESR=0x[0-9a-f]+ FAR=0x[0-9a-f]+\b"
        r"|OOM: terminating pid=\d+ resident_pages=\d+\b"
        r"|KERNEL PANIC:|KERNEL EXCEPTION(?:\s|:))", re.I)
    events = []
    for line in marker_text(value).splitlines():
        match = anchored.match(line) or embedded.search(line)
        if match:
            events.append(line[match.start():])
    return events


def artifact_paths(session: str, log: Path | None, screenshot: Path | None,
                   input_screenshot: Path | None) -> tuple[Path, Path, Path]:
    # The existing protocol-only Wayland gate owns wayland-uart.log. Keep the
    # compositor route distinct from it and from the established Qt baseline.
    prefix = {"qt": "desktop", "wayland": "compositor", "kwin": "kwin"}[session]
    if log is None:
        log = ROOT / "build" / (prefix + "-uart.log")
    if screenshot is None:
        screenshot = ROOT / "build" / (prefix + "-screen.ppm")
    if input_screenshot is None:
        input_screenshot = screenshot.with_name(
            screenshot.stem.removesuffix("-screen") + "-input-screen" + screenshot.suffix)
    require(len({log.resolve(), screenshot.resolve(), input_screenshot.resolve()}) == 3,
            "UART, desktop screenshot and input screenshot must use distinct paths")
    return log, screenshot, input_screenshot


class DesktopGuest(SerialGuest):
    """Keep long compositor startup diagnostics available while it is running."""
    live_log: Path | None = None

    def receive(self, timeout: float) -> None:
        start = len(self.transcript)
        super().receive(timeout)
        if self.live_log is not None and len(self.transcript) != start:
            with self.live_log.open("a", encoding="utf-8") as output:
                output.write(normalized(bytes(self.transcript[start:])))


def wait_ready(guest: SerialGuest) -> str:
    deadline = time.monotonic() + guest.timeout
    while time.monotonic() < deadline:
        output = marker_text(normalized(bytes(guest.transcript[guest.cursor:])))
        if re.search(r"(?m)^(?:QT_SHELL_STATUS:\d+|USER FAULT\b|OOM:|KERNEL PANIC|KERNEL EXCEPTION)[^\n]*\n", output):
            raise TestFailure(f"desktop startup failed before the Qt window: {output[-7000:]}")
        if re.search(r"KAMOME_QT_READY [^\n]*\n", output):
            return guest.expect(b"KAMOME_QT_READY ") + guest.expect(b"\n")
        if guest.eof:
            raise TestFailure(f"QEMU exited during desktop startup: {output[-7000:]}")
        guest.receive(0.1)
    raise TestFailure(f"desktop startup timed out: {normalized(bytes(guest.transcript[-7000:]))}")


def move_pointer(qmp: QMP, guest: SerialGuest, x: int, y: int) -> None:
    # The device is a relative mouse. Clamp to the bottom left, away from
    # KWin's default top-left overview corner, then use the reported geometry.
    for dx, dy in ((-32767, 32767), (x, y - 767)):
        qmp.execute("input-send-event", {"events": [
            {"type": "rel", "data": {"axis": "x", "value": dx}},
            {"type": "rel", "data": {"axis": "y", "value": dy}},
        ]})
        guest.receive(0.15)


def click(qmp: QMP, guest: SerialGuest) -> None:
    for down in (True, False):
        qmp.execute("input-send-event", {"events": [
            {"type": "btn", "data": {"down": down, "button": "left"}},
        ]})
        guest.receive(0.1)


def capture_window(qmp: QMP, guest: SerialGuest, path: Path) -> tuple[int, int, bytes]:
    path.parent.mkdir(parents=True, exist_ok=True)
    deadline = time.monotonic() + 10
    last = None
    while time.monotonic() < deadline:
        qmp.execute("screendump", {"filename": str(path.resolve())})
        width, height, rgb = pixels(path)
        colors = Counter(zip(rgb[0::3], rgb[1::3], rgb[2::3]))
        background = colors[(238, 244, 246)]
        button = colors[(23, 120, 145)]
        last = (width, height, background, button, len(colors))
        if width == 1024 and height == 768 and background > 300000 and button > 20000 and len(colors) > 100:
            print("PASS real Qt-drawn widgets, text and controls appear in virtio GPU scanout", flush=True)
            return width, height, rgb
        guest.receive(0.05)
    raise TestFailure(f"Qt window did not appear in the actual scanout: {last}")


def control_rectangle(width: int, height: int, rgb: bytes, color: tuple[int, int, int]) -> tuple[int, int, int, int]:
    """Find one substantial painted control using connected horizontal runs.

    Qt's fixed test palette gives the input a white interior and the button a
    teal background. Text holes and rounded corners do not split the component.
    Tiny glyph runs, window borders and full-screen backgrounds are excluded.
    """
    parents: list[int] = []
    bounds: list[list[int]] = []

    def root(index: int) -> int:
        while parents[index] != index:
            parents[index] = parents[parents[index]]
            index = parents[index]
        return index

    previous: list[tuple[int, int, int]] = []
    for y in range(height):
        current = []
        x = 0
        while x < width:
            index = (y * width + x) * 3
            if rgb[index] != color[0] or rgb[index + 1] != color[1] or rgb[index + 2] != color[2]:
                x += 1
                continue
            left = x
            while x < width:
                index = (y * width + x) * 3
                if rgb[index] != color[0] or rgb[index + 1] != color[1] or rgb[index + 2] != color[2]:
                    break
                x += 1
            if x - left < 8:
                continue
            identifier = len(parents)
            parents.append(identifier)
            bounds.append([left, y, x, y + 1, x - left])
            for old_left, old_right, old_id in previous:
                if left >= old_right or x <= old_left:
                    continue
                first, second = root(identifier), root(old_id)
                if first == second:
                    continue
                a, b = bounds[first], bounds[second]
                parents[second] = first
                bounds[first] = [min(a[0], b[0]), min(a[1], b[1]), max(a[2], b[2]),
                                 max(a[3], b[3]), a[4] + b[4]]
            current.append((left, x, identifier))
        previous = current
    candidates = []
    for identifier in {root(index) for index in range(len(parents))}:
        x0, y0, x1, y1, count = bounds[identifier]
        w, h = x1 - x0, y1 - y0
        if (width // 2 <= w <= width - 24 and 32 <= h <= height // 4
                and x0 >= 8 and x1 <= width - 8 and y0 >= 8 and y1 <= height - 8
                and count >= w * h * 0.65):
            candidates.append((x0, y0, x1, y1))
    require(len(candidates) == 1,
            f"scanout must contain one unambiguous control of color {color}; found {candidates}")
    return candidates[0]


def visible_control_centers(width: int, height: int, rgb: bytes) -> tuple[int, int, int, int]:
    require(len(rgb) == width * height * 3, "invalid control-detection image")
    entry = control_rectangle(width, height, rgb, (255, 255, 255))
    button = control_rectangle(width, height, rgb, (23, 120, 145))
    ew, bw = entry[2] - entry[0], button[2] - button[0]
    require(min(ew, bw) >= max(ew, bw) * 0.9
            and abs(entry[0] - button[0]) <= 12 and abs(entry[2] - button[2]) <= 12
            and 4 <= button[1] - entry[3] <= height // 4,
            f"visible input/button rectangles have an unexpected layout: {entry}, {button}")
    return ((entry[0] + entry[2] - 1) // 2, (entry[1] + entry[3] - 1) // 2,
            (button[0] + button[2] - 1) // 2, (button[1] + button[3] - 1) // 2)


def guest_status(guest: SerialGuest, command: str) -> tuple[int, str]:
    output = marker_text(guest.command(command + "; printf '\\nDESKTOP_CHECK_STATUS:%s\\n' $?"))
    statuses = re.findall(r"^DESKTOP_CHECK_STATUS:(\d+)\s*$", output, re.M)
    require(len(statuses) == 1, "missing guest teardown check status: " + output[-3000:])
    return int(statuses[0]), output


def check_wrapper_teardown(guest: SerialGuest, session: str) -> None:
    """Verify the real wrapper's waits and saved PIDs after its normal return.

    Wayland directly waits its Qt child. KWin owns its --exit-with-session Qt
    child, while the wrapper waits KWin, the bridge and the session bus. The Qt
    EXIT:0 marker is checked separately before entering this function.
    """
    require(session in ("wayland", "kwin"), "teardown check requires a native session wrapper")
    uart = marker_text(normalized(bytes(guest.transcript)))
    starts = re.findall(r"^KAMOME_DESKTOP_SESSION_START mode=" + session
                        + r" pid=(\d+) state=(/tmp/kamome-kde-\d+)\s*$", uart, re.M)
    require(len(starts) == 1, "missing or ambiguous actual desktop wrapper start")
    wrapper, state = int(starts[0][0]), starts[0][1]
    require(wrapper > 1 and state == f"/tmp/kamome-kde-{wrapper}", "invalid actual wrapper state path")
    roles = ("wrapper", "compositor", "client") + (("kwin", "dbus") if session == "kwin" else ())
    status, output = guest_status(guest, "for role in " + " ".join(roles) + "; do "
                                  + 'printf "DESKTOP_SAVED_PID:%s:" "$role"; '
                                  + f'cat {state}/"$role".pid; done; '
                                  + f'printf "DESKTOP_EXIT_STATUS:"; cat {state}/exit.status')
    require(status == 0, "cannot read the real wrapper's saved teardown state: " + output[-3000:])
    saved = re.findall(r"^DESKTOP_SAVED_PID:(\w+):(\d+)\s*$", output, re.M)
    pids = {role: int(pid) for role, pid in saved}
    require(len(saved) == len(roles) and set(pids) == set(roles), "incomplete actual session PID files")
    require(pids["wrapper"] == wrapper and all(pid > 1 for pid in pids.values())
            and len(set(pids.values())) == len(pids), "session PID files are invalid or alias one process")
    require(re.findall(r"^DESKTOP_EXIT_STATUS:(\d+)\s*$", output, re.M) == ["0"],
            "the actual wrapper exit.status is not zero")
    require(re.findall(r"^KAMOME_DESKTOP_SESSION_EXIT mode=" + session + r" status=(\d+)\s*$", uart, re.M) == ["0"],
            "the actual wrapper did not report exactly one successful session exit")
    reaped = ("kwin", "compositor", "dbus") if session == "kwin" else ("client", "compositor")
    for role in reaped:
        statuses = re.findall(r"^KAMOME_DESKTOP_REAP role=" + role + r" pid=" + str(pids[role])
                              + r" status=(\d+)\s*$", uart, re.M)
        require(statuses == ["0"], "missing or abnormal real wait status for " + role + ": " + repr(statuses))
    if session == "kwin":
        ready_pids = re.findall(r"^KAMOME_KWIN_READY pid=(\d+) version=[^\n]+$", uart, re.M)
        require(ready_pids == [str(pids["kwin"])], "KWin readiness did not identify the actual saved KWin process")
    deadline = time.monotonic() + min(10.0, guest.timeout)
    while time.monotonic() < deadline:
        status, output = guest_status(guest, " && ".join(f"test ! -d /proc/{pid}" for pid in pids.values()))
        if status == 0:
            print(f"PASS {session} wrapper reaps its actual session processes and records exit status zero", flush=True)
            return
        guest.receive(0.25)
    raise TestFailure("known session processes survived or remain unreaped after the wrapper returned: " + str(pids))


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("kernel", nargs="?", type=Path, default=ROOT / "build/kernel.elf")
    parser.add_argument("--archive", type=Path, default=ROOT / "build/desktop/runtime.kar")
    parser.add_argument("--qemu", default=os.environ.get("QEMU", "qemu-system-aarch64"))
    parser.add_argument("--timeout", type=float, default=180)
    parser.add_argument("--session", choices=("qt", "wayland", "kwin"), default="qt")
    parser.add_argument("--log", type=Path,
                        help="UART log; defaults to desktop-, compositor- or kwin-uart.log by session")
    parser.add_argument("--screenshot", type=Path,
                        help="window image; defaults to desktop-, compositor- or kwin-screen.ppm by session")
    parser.add_argument("--input-screenshot", type=Path,
                        help="input result image; defaults to the screenshot prefix plus -input-screen")
    args = parser.parse_args()
    args.log, args.screenshot, args.input_screenshot = artifact_paths(
        args.session, args.log, args.screenshot, args.input_screenshot)
    require(args.kernel.is_file() and args.archive.is_file(), "missing kernel or runtime archive")
    qemu_path = shutil.which(args.qemu)
    require(qemu_path is not None, f"QEMU executable not found: {args.qemu}")
    with tempfile.TemporaryDirectory(prefix="kamome-qt-") as temporary:
        control = Path(temporary) / "qmp"
        QMP.create_pipe(control)
        args.log.parent.mkdir(parents=True, exist_ok=True)
        args.log.write_text("")
        guest = DesktopGuest([
            qemu_path, "-machine", "virt,secure=off,virtualization=off,gic-version=2",
            "-cpu", "cortex-a53", "-m", "3072M", "-smp", "1", "-display", "none",
            "-monitor", "none", "-serial", "stdio", "-nic", "none", "-qmp", f"pipe:{control}",
            "-global", "virtio-mmio.force-legacy=false", "-device", "virtio-rng-device",
            "-device", "virtio-gpu-device", "-device", "virtio-keyboard-device", "-device", "virtio-mouse-device",
            "-append", "kamome.desktop=1", "-kernel", str(args.kernel.resolve()),
            "-device", f"loader,file={args.archive.resolve()},addr=0xc0000000,force-raw=on",
        ], b"/ # ", args.timeout)
        guest.live_log = args.log
        qmp = None
        try:
            qmp = QMP(control, guest, args.timeout)
            boot = guest.expect()
            require("Kamome init: PID 1" in boot and "SELFTEST PASS" in boot,
                    "desktop did not boot the actual init and shell")
            commands = {"qt": "/share/kamome/start-qt.sh --test",
                        "wayland": "/share/kamome/start-kde.sh --compositor-test",
                        "kwin": "/share/kamome/start-kde.sh --kwin-test"}
            guest.send((commands[args.session] + "; echo QT_SHELL_STATUS:$?\n").encode("ascii"))
            output = wait_ready(guest)
            ready = re.search(r"KAMOME_QT_READY Qt=(\S+) platform=(\S+) entry=(\d+),(\d+) button=(\d+),(\d+)", output)
            require(ready is not None, f"missing Qt runtime geometry: {output[-2000:]}")
            expected_platform = "linuxfb" if args.session == "qt" else "wayland"
            require(ready.group(1) == "6.8.3" and ready.group(2) == expected_platform,
                    f"the pinned Qt runtime or {expected_platform} platform did not execute")
            reported = tuple(map(int, ready.groups()[2:]))
            scanout = capture_window(qmp, guest, args.screenshot)
            entry_x, entry_y, button_x, button_y = visible_control_centers(*scanout)
            print(f"INFO Qt-reported control coordinates {reported}; actual GPU control centers "
                  f"{(entry_x, entry_y, button_x, button_y)}", flush=True)
            move_pointer(qmp, guest, entry_x, entry_y)
            click(qmp, guest)
            for letter in "kamome":
                qmp.key(letter, True)
                qmp.key(letter, False)
                guest.receive(0.05)
            move_pointer(qmp, guest, button_x, button_y)
            click(qmp, guest)
            # Preserve the real post-injection state even if input completion
            # stalls. A successful run overwrites this with the queued repaint
            # below; failed runs retain the GPU evidence for diagnosis.
            args.input_screenshot.parent.mkdir(parents=True, exist_ok=True)
            qmp.execute("screendump", {"filename": str(args.input_screenshot.resolve())})
            guest.expect(b"KAMOME_QT_INPUT_PASS")
            # The callback prints its marker before Qt returns to the event
            # loop. Let the real queued repaint reach virtio GPU scanout.
            repaint_deadline = time.monotonic() + 0.2
            while time.monotonic() < repaint_deadline:
                guest.receive(min(0.05, repaint_deadline - time.monotonic()))
            capture_window(qmp, guest, args.input_screenshot)
            output = guest.expect()
            require("KAMOME_QT_EXIT:0" in output and "QT_SHELL_STATUS:0" in output,
                    f"the real Qt process did not exit cleanly: {output[-2000:]}")
            if args.session != "qt":
                check_wrapper_teardown(guest, args.session)
            print("PASS real keyboard text and mouse click traverse virtio, evdev and Qt", flush=True)
            print("PASS real Qt returns status zero to the ordinary shell under PID 1", flush=True)
            guest.send(b"initctl poweroff\n")
            require(guest.wait_exit() == 0, "PID 1 did not power off QEMU cleanly")
            events = unexpected_kernel_events(normalized(bytes(guest.transcript)))
            require(not events, f"unexpected events in the complete final UART: {events!r}")
            print(f"ALL QT DESKTOP PREREQUISITE TESTS PASSED session={args.session}", flush=True)
            return 0
        finally:
            if qmp is not None:
                qmp.close()
            guest.close()
            args.log.parent.mkdir(parents=True, exist_ok=True)
            args.log.write_text(normalized(bytes(guest.transcript)), encoding="utf-8")


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except (TestFailure, OSError, ValueError) as error:
        print(f"FAIL: {error}", file=sys.stderr)
        raise SystemExit(1)
