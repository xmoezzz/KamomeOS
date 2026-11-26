#!/usr/bin/env python3
"""Exercise real Plasma launches, player frames, and editor saves under QEMU."""
from __future__ import annotations

from pathlib import Path
import re
from tempfile import TemporaryDirectory

from test_graphics import QMP, pixels
from test_plasma import (
    ROOT, PlasmaGuest, Pointer, capture_stable, changed_pixels, checked, click, dbus,
    pump, variant_number, wait_for_desktop, wait_for_session,
)
from test_qemu import require

OUTPUT = ROOT / 'build/desktop-tools'


def key(qmp: QMP, guest: PlasmaGuest, code: str, modifier: str | None = None) -> None:
    if modifier:
        qmp.key(modifier, True)
    qmp.key(code, True)
    pump(guest, .04)
    qmp.key(code, False)
    if modifier:
        qmp.key(modifier, False)
    pump(guest, .04)


def type_text(qmp: QMP, guest: PlasmaGuest, value: str) -> None:
    codes = {' ': 'spc'}
    for character in value:
        key(qmp, guest, codes.get(character, character))


def capture(qmp: QMP, name: str) -> bytes:
    path = OUTPUT / (name + '.ppm')
    qmp.execute('screendump', {'filename': str(path)})
    width, height, rgb = pixels(path)
    require((width, height) == (1024, 768), 'unexpected output dimensions')
    return rgb


def frame(guest: PlasmaGuest, qmp: QMP, pointer: Pointer, title: str) -> tuple[int, ...]:
    query = dbus('org.kde.KWin', '/KWin', 'org.kde.KWin.queryWindowInfo')
    checked(guest, query + ' >/tmp/tools-window.txt 2>&1 & query_pid=$!; kill -0 "$query_pid"', 'query window')
    pump(guest, .65)
    pointer.move(512, 370)
    click(qmp, guest)
    reply = checked(guest, 'wait "$query_pid"; result=$?; cat /tmp/tools-window.txt; test "$result" -eq 0', 'read window')
    require(re.search(r'string "caption"\s+variant\s+string "[^"\n]*' + re.escape(title), reply),
            'expected real window caption ' + title + ': ' + reply[-4500:])
    return tuple(round(variant_number(reply, name)) for name in ('x', 'y', 'width', 'height'))


def main() -> None:
    OUTPUT.mkdir(parents=True, exist_ok=True)
    with TemporaryDirectory(prefix='kamome-tools-test-') as work:
        control = Path(work) / 'qmp'
        QMP.create_pipe(control)
        guest = PlasmaGuest(['bash', str(ROOT / 'scripts/run_desktop.sh'), '--headless', '--cold',
                             '-qmp', f'pipe:{control}'], b'/ # ', 180)
        guest.live_log = OUTPUT / 'integration-uart.log'
        guest.live_log.write_text('')
        qmp = None
        try:
            qmp = QMP(control, guest, guest.timeout)
            guest.expect()
            status = checked(guest, 'initctl status', 'verify Plasma autostart')
            service = re.search(r'^desktop running pid=([1-9][0-9]*) starts=1 status=0$', status, re.M)
            require(service is not None, 'PID 1 did not start the desktop service')
            wrapper = int(service.group(1))
            services = wait_for_session(guest, wrapper, f'/tmp/kamome-kde-{wrapper}')
            wait_for_desktop(guest, services, {})
            desktop = capture_stable(guest, qmp, OUTPUT / 'integration-desktop.ppm', (128, 96, 896, 672),
                                     require_drawn_desktop=True)
            pointer = Pointer(guest, qmp)
            # Kickoff is at the bottom left of the packaged 1024x768 panel.
            pointer.move(32, 748)
            click(qmp, guest)
            menu = capture_stable(guest, qmp, OUTPUT / 'integration-menu-open.ppm', (80, 280, 510, 565),
                                  desktop, 20000)
            pointer.move(352, 243)
            click(qmp, guest)
            type_text(qmp, guest, 'kamome player')
            capture_stable(guest, qmp, OUTPUT / 'integration-menu.ppm', (22, 310, 210, 344), menu, 2000)
            key(qmp, guest, 'ret')
            pump(guest, 2.0)
            capture(qmp, 'integration-player-empty')
            x, y, w, h = frame(guest, qmp, pointer, 'Kamome Player')
            print('Actual application menu launched Kamome Player:', x, y, w, h, flush=True)
            pointer.move(x + 144, y + 48)
            click(qmp, guest)
            pump(guest, .85)
            first = capture(qmp, 'integration-player-first')
            pump(guest, .35)
            second = capture(qmp, 'integration-player-live')
            region = (x + 70, y + 100, x + w - 70, y + h - 115)
            changed = changed_pixels(first, second, 1024, region)
            require(changed > 1000, f'H.264 scanout did not move: {changed} pixels')
            pointer.move(x + 48, y + h - 40)
            click(qmp, guest)
            pump(guest, .4)
            paused = capture(qmp, 'integration-player-paused')
            pump(guest, .45)
            still = capture(qmp, 'integration-player-paused-next')
            require(changed_pixels(paused, still, 1024, region) == 0, 'pause did not stop the decoded video')
            click(qmp, guest)
            pump(guest, .45)
            resumed = capture(qmp, 'integration-player-resumed')
            require(changed_pixels(still, resumed, 1024, region) > 1000, 'play did not resume the decoded video')
            print(f'Live H.264 scanout changed in {changed} pixels, froze on pause, and advanced on resume.', flush=True)
            key(qmp, guest, 'f4', 'alt')
            checked(guest, "mkdir -p /tmp/kamome-tools-test && printf 'initial' >/tmp/kamome-tools-test/note.txt",
                    'prepare a writable real guest file')
            checked(guest, 'FONTCONFIG_FILE=/etc/fonts/kamome-fonts.conf /usr/bin/kamome-tools files /tmp/kamome-tools-test '
                           '>/tmp/kamome-files.log 2>&1 & browser=$!; kill -0 "$browser"', 'start files browser')
            pump(guest, 1.35)
            capture(qmp, 'integration-files')
            x, y, w, h = frame(guest, qmp, pointer, 'Kamome Files')
            pointer.move(x + 40, y + 72)
            click(qmp, guest)
            pointer.move(x + 54, y + h - 43)
            click(qmp, guest)
            pump(guest, 1.0)
            capture(qmp, 'integration-editor')
            x, y, w, h = frame(guest, qmp, pointer, 'note.txt')
            pointer.move(x + 90, y + 110)
            click(qmp, guest)
            key(qmp, guest, 'end', 'ctrl')
            type_text(qmp, guest, ' saved')
            key(qmp, guest, 's', 'ctrl')
            pump(guest, .8)
            capture(qmp, 'integration-editor-saved')
            checked(guest, 'test "$(cat /tmp/kamome-tools-test/note.txt)" = "initial saved"', 'verify actual saved bytes')
            print('Kamome Files opened a real guest file in the Editor, and Ctrl+S saved the new contents.', flush=True)
            guest.send(b'initctl poweroff\n')
            require(guest.wait_exit() == 0, 'guest did not power off cleanly')
        finally:
            if qmp:
                qmp.close()
            guest.close()


if __name__ == '__main__':
    main()
