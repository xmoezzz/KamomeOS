#!/usr/bin/env python3
"""Verify Plasma's native shutdown prompt and PID 1 poweroff under QEMU."""
from __future__ import annotations

import argparse
from pathlib import Path
import re
from tempfile import TemporaryDirectory
import time

from test_graphics import QMP
from test_plasma import (
    ROOT, PlasmaGuest, Pointer, capture_stable, checked, click, dbus, owner_pid,
    wait_for_desktop, wait_for_session,
)
from test_qemu import normalized, require

OUTPUT = ROOT / 'build/desktop-power'
PROMPT_REGION = (680, 220, 940, 610)
MENU_REGION = (80, 280, 510, 565)


def press(qmp: QMP, guest: PlasmaGuest, key: str) -> None:
    qmp.key(key, True)
    guest.receive(0.05)
    qmp.key(key, False)


def open_shutdown(qmp: QMP, guest: PlasmaGuest, pointer: Pointer, desktop: bytes) -> None:
    # The packaged 1024x768 Kickoff menu places Shut Down in its footer.
    pointer.move(32, 748)
    click(qmp, guest)
    capture_stable(guest, qmp, OUTPUT / 'shutdown-menu.ppm', MENU_REGION, desktop, 20000)
    pointer.move(492, 689)
    click(qmp, guest)
    capture_stable(guest, qmp, OUTPUT / 'shutdown-prompt.ppm', PROMPT_REGION, desktop, 20000)
    greeter, _ = owner_pid(guest, 'org.kde.LogoutPrompt')
    require(greeter > 1, 'the drawn prompt is missing the KDE greeter')
    process = checked(guest, f'ls -ld /proc/{greeter}/exe', 'identify the native greeter')
    require('-> /usr/lib/libexec/ksmserver-logout-greeter' in process, 'unexpected shutdown greeter')


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--resume', action='store_true', help='test the saved desktop instead of a fresh guest')
    args = parser.parse_args()
    OUTPUT.mkdir(parents=True, exist_ok=True)
    with TemporaryDirectory(prefix='kamome-desktop-power-') as directory:
        control = Path(directory) / 'qmp'
        QMP.create_pipe(control)
        boot = '--resume' if args.resume else '--cold'
        guest = PlasmaGuest(['bash', str(ROOT / 'scripts/run_desktop.sh'), '--headless', boot,
                            '-qmp', f'pipe:{control}'], b'/ # ', 180)
        qmp = None
        try:
            qmp = QMP(control, guest, guest.timeout)
            if args.resume:
                guest.expect(b'Restoring the ready Plasma desktop.')
                deadline = time.monotonic() + guest.timeout
                while not qmp.execute('query-status')['running']:
                    require(time.monotonic() < deadline, 'the saved desktop did not resume')
                    guest.receive(0.1)
                guest.send(b'\n')
            guest.expect()
            status = checked(guest, 'initctl status', 'inspect PID 1')
            service = re.search(r'^desktop running pid=([1-9][0-9]*) starts=1 status=0$', status, re.M)
            require(service is not None, 'PID 1 did not start Plasma')
            pid = int(service.group(1))
            pids = wait_for_session(guest, pid, f'/tmp/kamome-kde-{pid}')
            wait_for_desktop(guest, pids, {})

            capability = checked(guest, dbus('org.freedesktop.login1', '/org/freedesktop/login1',
                                       'org.freedesktop.login1.Manager.CanPowerOff'), 'query power capability')
            require('string "yes"' in capability, 'the current desktop user cannot power off')
            desktop = capture_stable(guest, qmp, OUTPUT / 'shutdown-desktop.ppm', (128, 96, 896, 672),
                                     require_drawn_desktop=True)
            pointer = Pointer(guest, qmp)
            open_shutdown(qmp, guest, pointer, desktop)
            press(qmp, guest, 'esc')
            capture_stable(guest, qmp, OUTPUT / 'shutdown-cancelled.ppm', PROMPT_REGION, desktop,
                           maximum_change=64)
            status = checked(guest, 'initctl status', 'verify cancellation leaves PID 1 running')
            require('state=running' in status, 'cancelling the KDE prompt initiated shutdown')

            open_shutdown(qmp, guest, pointer, desktop)
            press(qmp, guest, 'ret')
            require(guest.wait_exit() == 0, 'KDE confirmation did not power off QEMU')
            uart = normalized(bytes(guest.transcript))
            require('init: shutdown requested' in uart, 'guest PID 1 did not perform the shutdown')
            print('PASS native Plasma Shut Down, cancellation, confirmation, and PID 1 poweroff.')
        finally:
            if qmp is not None:
                qmp.close()
            guest.close()
            log = 'shutdown-resume-uart.log' if args.resume else 'shutdown-uart.log'
            (OUTPUT / log).write_text(normalized(bytes(guest.transcript)), encoding='utf-8')


if __name__ == '__main__':
    main()
