#!/usr/bin/env python3
"""Prepare or locate a local QEMU checkpoint of a freshly started Plasma desktop."""
from __future__ import annotations

import argparse
from contextlib import contextmanager
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import time


ROOT = Path(__file__).resolve().parent.parent
STATE_DIR = ROOT / 'build/desktop/resume'
KERNEL = ROOT / 'build/kernel.elf'
ARCHIVE = ROOT / 'build/desktop/runtime.kar'
LAUNCHER = ROOT / 'scripts/run_desktop.sh'
DESKTOP_REGION = (128, 96, 896, 672)


def file_identity(path: Path) -> tuple:
    path = path.resolve(strict=True)
    info = path.stat()
    return str(path), info.st_dev, info.st_ino, info.st_size, info.st_mtime_ns, info.st_ctime_ns


def state_path(qemu: Path, accel: str, cpus: int) -> Path:
    host = os.uname()
    config = (2, host.sysname, host.release, host.machine, accel, cpus,
              *(file_identity(path) for path in (qemu, KERNEL, ARCHIVE, LAUNCHER)))
    key = hashlib.sha256(json.dumps(config).encode()).hexdigest()
    return STATE_DIR / f'{key}.state'


def is_snapshot(path: Path) -> bool:
    if path.is_symlink() or not path.is_file():
        return False
    with path.open('rb') as stream:
        return stream.read(8) == b'QEVM\x00\x00\x00\x03'


def resume_guest(monitor, guest) -> None:
    deadline = time.monotonic() + monitor.timeout
    while True:
        status = monitor.execute('query-status')['status']
        if status == 'running':
            return
        if status == 'paused':
            monitor.execute('cont')
            return
        if status not in ('inmigrate', 'restore-vm', 'prelaunch') or time.monotonic() >= deadline:
            raise RuntimeError(f'QEMU checkpoint failed to resume: {status}')
        guest.receive(0.05)


def launch(stream: Path, command: list[str]) -> int:
    sys.path.insert(0, str(ROOT / 'Tests'))
    from test_graphics import QMP

    class AttachedConsole:
        def __init__(self, process: subprocess.Popen):
            self.process = process

        def receive(self, timeout: float) -> None:
            # QEMU owns the actual terminal. The controller reads only QMP.
            if timeout > 0:
                time.sleep(timeout)

    if not command or not is_snapshot(stream):
        raise ValueError('missing QEMU command or complete checkpoint')
    with tempfile.TemporaryDirectory(prefix='kamome-resume-control-') as directory:
        control = Path(directory) / 'qmp'
        QMP.create_pipe(control)
        with subprocess.Popen([*command, '-qmp', f'pipe:{control}', '-incoming', f'file:{stream}']) as process:
            guest = AttachedConsole(process)
            try:
                monitor = QMP(control, guest, 180)
                try:
                    resume_guest(monitor, guest)
                finally:
                    monitor.close()
                return process.wait()
            except BaseException:
                if process.poll() is None:
                    process.terminate()
                raise


def prepare(qemu: Path, accel: str, cpus: int, destination: Path) -> None:
    # Reuse the guest acceptance helpers to identify a real, drawn session.
    sys.path.insert(0, str(ROOT / 'Tests'))
    from test_graphics import QMP, pixels
    from test_plasma import (
        PlasmaGuest, Pointer, capture_stable, changed_pixels, checked, click, desktop_region,
        desktop_render_state, inspect_panel, wait_for_desktop, wait_for_session,
    )
    from test_qemu import require

    os.environ.update(QEMU=str(qemu), KAMOME_ACCEL=accel, KAMOME_CPUS=str(cpus))
    STATE_DIR.mkdir(parents=True, exist_ok=True)

    @contextmanager
    def guest_session(scratch: Path, label: str, *extra: str):
        control = scratch / label
        QMP.create_pipe(control)
        guest = PlasmaGuest(['bash', str(LAUNCHER), '--headless', '--cold',
                             '-qmp', f'pipe:{control}', *extra], b'/ # ', 180)
        log = STATE_DIR / f'{label}-uart.log'
        log.write_text('')
        guest.live_log = log
        try:
            monitor = QMP(control, guest, guest.timeout)
            try:
                yield guest, monitor
            finally:
                monitor.close()
        finally:
            guest.close()

    with tempfile.TemporaryDirectory(prefix='.prepare-', dir=STATE_DIR) as directory:
        scratch = Path(directory)
        stream = scratch / 'desktop.state'
        with guest_session(scratch, 'save') as (guest, monitor):
            print('Starting a fresh desktop to prepare its checkpoint…', flush=True)
            guest.expect()
            status = checked(guest, 'initctl status', 'query the supervised desktop')
            wrapper = re.search(r'^desktop running pid=([1-9][0-9]*) starts=1 status=0$', status, re.M)
            require(wrapper is not None, 'the desktop service did not start')
            pid = int(wrapper.group(1))
            pids = wait_for_session(guest, pid, f'/tmp/kamome-kde-{pid}')
            wait_for_desktop(guest, pids, {})
            capture_stable(guest, monitor, scratch / 'source.ppm', DESKTOP_REGION, require_drawn_desktop=True)
            print('Plasma is drawn. Pausing and saving its QEMU state…', flush=True)
            monitor.execute('stop')
            require(monitor.execute('query-status')['status'] == 'paused', 'QEMU did not pause')
            monitor.execute('migrate', {'uri': f'file:{stream}'})
            deadline = time.monotonic() + guest.timeout
            while True:
                result = monitor.execute('query-migrate')
                if result.get('status') == 'completed':
                    break
                require(result.get('status') not in ('failed', 'cancelled') and time.monotonic() < deadline,
                        f'QEMU checkpoint did not complete: {result}')
                guest.receive(0.1)

        require(is_snapshot(stream), 'QEMU did not produce a complete migration stream')
        started = time.monotonic()
        with guest_session(scratch, 'restore', '-incoming', f'file:{stream}') as (guest, monitor):
            resume_guest(monitor, guest)
            screen = scratch / 'restored.ppm'
            monitor.execute('screendump', {'filename': str(screen)})
            width, height, rgb = pixels(screen)
            require((width, height) == (1024, 768) and desktop_render_state(rgb, width, DESKTOP_REGION)['ready'],
                    'the restored VM did not immediately display its desktop')
            visible = time.monotonic() - started
            guest.send(b'\n')
            guest.expect()
            status = checked(guest, 'initctl status', 'check restored desktop service')
            require(f'desktop running pid={pid} starts=1 status=0' in status,
                    'the saved Plasma service did not resume')
            interactive = time.monotonic() - started

            state_dir = f'/tmp/kamome-kde-{pid}'
            pids = wait_for_session(guest, pid, state_dir)
            state, panel, widget = wait_for_desktop(guest, pids, {})
            pointer = Pointer(guest, monitor)
            frame = inspect_panel(guest, monitor, pointer, state_dir, state, panel, widget)
            region = desktop_region(frame, panel['location'])
            pointer.move(1000, 24)
            baseline = capture_stable(guest, monitor, screen, region, require_drawn_desktop=True)
            area = (region[2] - region[0]) * (region[3] - region[1])
            minimum = max(10000, area // 50)
            pointer.move(*frame['launcher_point'])
            click(monitor, guest)
            pointer.move(1000, 24)
            opened = capture_stable(guest, monitor, screen, region, baseline,
                                    minimum_change=minimum, maximum_change=area * 98 // 100)
            monitor.key('esc', True)
            monitor.key('esc', False)
            closed = capture_stable(guest, monitor, screen, region, baseline, maximum_change=max(512, area // 500))
            require(changed_pixels(opened, closed, 1024, region) >= minimum,
                    'the restored launcher did not respond to Escape')
            guest.send(b'initctl poweroff\n')
            require(guest.wait_exit() == 0, 'restored guest failed to shut down')

        require(destination == state_path(qemu, accel, cpus), 'boot inputs changed while preparing the checkpoint')
        stream.chmod(0o600)
        stream.replace(destination)
        print(f'Saved {destination.stat().st_size / (1024**3):.2f} GiB of local VM state. '
              f'Desktop visible in {visible:.2f}s, shell responding in {interactive:.2f}s. '
              'Mouse and keyboard verified.', flush=True)


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    actions = parser.add_subparsers(dest='action', required=True)
    for name in ('locate', 'prepare'):
        action = actions.add_parser(name)
        action.add_argument('--qemu', type=Path, required=True)
        action.add_argument('--accel', choices=('hvf', 'tcg'), required=True)
        action.add_argument('--cpus', type=int, required=True)
    start = actions.add_parser('launch')
    start.add_argument('stream', type=Path)
    start.add_argument('command', nargs=argparse.REMAINDER)
    args = parser.parse_args()
    try:
        if args.action == 'launch':
            command = args.command[1:] if args.command[:1] == ['--'] else args.command
            return launch(args.stream, command)
        path = state_path(args.qemu, args.accel, args.cpus)
        if args.action == 'locate':
            if not is_snapshot(path):
                return 1
            print(path)
        else:
            prepare(args.qemu.resolve(), args.accel, args.cpus, path)
        return 0
    except (RuntimeError, OSError, ValueError) as error:
        print(f'Desktop checkpoint: {error}', file=sys.stderr)
        return 1


if __name__ == '__main__':
    raise SystemExit(main())
