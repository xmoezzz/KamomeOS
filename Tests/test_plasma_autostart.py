#!/usr/bin/env python3
"""Verify that the desktop launcher boots a real PID 1-managed Plasma session."""
from __future__ import annotations

import argparse
from pathlib import Path
import re
import tempfile
import time

from test_graphics import QMP
from test_plasma import (
    ROOT, PlasmaGuest, capture_stable, check_init, checked, wait_for_desktop, wait_for_session,
)
from test_qemu import TestFailure, normalized, require


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--log', type=Path, default=ROOT / 'build/plasma-autostart-uart.log')
    parser.add_argument('--screenshot', type=Path, default=ROOT / 'build/plasma-autostart-screen.ppm')
    args = parser.parse_args()
    args.log.parent.mkdir(parents=True, exist_ok=True)
    args.log.write_text('', encoding='utf-8')
    with tempfile.TemporaryDirectory(prefix='kamome-plasma-autostart-') as temporary:
        control = Path(temporary) / 'qmp'
        QMP.create_pipe(control)
        started = time.monotonic()
        guest = PlasmaGuest(['bash', str(ROOT / 'scripts/run_desktop.sh'), '--headless', '--cold',
                            '-qmp', f'pipe:{control}'], b'/ # ', 180)
        guest.live_log = args.log
        qmp = None
        try:
            qmp = QMP(control, guest, guest.timeout)
            boot = guest.expect()
            console_seconds = time.monotonic() - started
            require('Desktop archive: installed' in boot and 'SELFTEST PASS' in boot,
                    'guest did not boot with the real desktop archive')
            check_init(guest)
            output = checked(guest, '/bin/initctl status', 'query supervised desktop service')
            service = re.search(r'^desktop running pid=([1-9][0-9]*) starts=1 status=0$', output, re.M)
            require(service is not None, 'PID 1 did not start the desktop service: ' + output)
            wrapper = int(service.group(1))
            checked(guest, f"grep -Eq '^PPid:[[:space:]]*1$' /proc/{wrapper}/status",
                    'verify the desktop wrapper is a real child of PID 1')
            state_dir = f'/tmp/kamome-kde-{wrapper}'
            pids = wait_for_session(guest, wrapper, state_dir)
            session_seconds = time.monotonic() - started
            wait_for_desktop(guest, pids, {})
            # Check the wallpaper inside the 1024x768 output, away from the
            # panel and edges. The separate session test exercises mouse input.
            capture_stable(guest, qmp, args.screenshot.resolve(), (128, 96, 896, 672),
                           require_drawn_desktop=True)
            desktop_seconds = time.monotonic() - started
            guest.send(b'initctl poweroff\n')
            require(guest.wait_exit() == 0, 'PID 1 did not power off the autostarted session')
            print(f'PASS PID 1 autostart: console={console_seconds:.2f}s, session={session_seconds:.2f}s, '
                  f'drawn desktop={desktop_seconds:.2f}s', flush=True)
            return 0
        except (TestFailure, OSError, ValueError) as error:
            print(f'FAIL {error}', flush=True)
            return 1
        finally:
            if qmp is not None:
                qmp.close()
            guest.close()
            args.log.write_text(normalized(bytes(guest.transcript)), encoding='utf-8')


if __name__ == '__main__':
    raise SystemExit(main())
