#!/usr/bin/env python3
"""Exercise the actual upstream D-Bus session bus in the normal Kamome guest.

The desktop archive supplies unmodified Alpine dbus-daemon/dbus-send and their
libraries. A client fixture probes authentication; it never implements a bus.
Reference: https://dbus.freedesktop.org/doc/dbus-send.1.html
"""
from __future__ import annotations

import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import shlex
import shutil
import sys
import time

from test_qemu import SerialGuest, TestFailure, normalized, require

ROOT = Path(__file__).resolve().parent.parent
DBUS_VERSION = '1.16.2'
BUS_SOCKET = '/run/kamome-dbus/session-bus'
BUS_ADDRESS = 'unix:path=' + BUS_SOCKET
DAEMON_LOG = '/tmp/kamome-dbus-daemon.log'
AUTH_PROGRAM = '/usr/libexec/kamome/dbus-auth-test'
AUTH_MARKERS = (
    'PASS DBUS AUTH real Unix peer credentials and EXTERNAL identity',
    'PASS DBUS AUTH forged identity rejected before valid retry',
    'PASS DBUS AUTH anonymous mechanism rejected before valid retry',
    'DBUS AUTH TESTS PASSED',
)


def sha256(path: Path) -> str:
    value = hashlib.sha256()
    with path.open('rb') as stream:
        for block in iter(lambda: stream.read(1024 * 1024), b''):
            value.update(block)
    return value.hexdigest()


def shell(guest: SerialGuest, command: str) -> tuple[int, str]:
    output = guest.command(command + "; printf '\\nDBUS_COMMAND_RC:%s\\n' $?")
    statuses = re.findall(r'^DBUS_COMMAND_RC:(\d+)\s*$', output, re.M)
    require(bool(statuses), 'missing guest command status: ' + output[-3000:])
    return int(statuses[-1]), output


def checked(guest: SerialGuest, command: str, label: str) -> str:
    status, output = shell(guest, command)
    require(status == 0, f'{label} exited {status}: {output[-5000:]}')
    return output


def call(member: str, *arguments: str, sender: str | None = None) -> str:
    command = ('/usr/bin/dbus-send --bus="$DBUS_SESSION_BUS_ADDRESS" --print-reply '
               '--reply-timeout=10000 --dest=org.freedesktop.DBus ')
    if sender is not None:
        command += '--sender=' + shlex.quote(sender) + ' '
    return command + '/org/freedesktop/DBus org.freedesktop.DBus.' + member + ''.join(
        ' ' + shlex.quote(value) for value in arguments)


def single_uint32(output: str) -> int:
    values = re.findall(r'^\s*uint32 (\d+)\s*$', output, re.M)
    require(len(values) == 1, 'expected exactly one uint32 method reply: ' + output[-3000:])
    return int(values[0])


def bus_id(output: str) -> str:
    values = re.findall(r'^\s*string "([0-9a-fA-F]{32})"\s*$', output, re.M)
    require(len(values) == 1, 'GetId did not return exactly one 128-bit bus ID: ' + output[-3000:])
    return values[0].lower()


def check_init(guest: SerialGuest) -> None:
    output = checked(guest, '/bin/initctl status', 'query actual PID 1')
    require(re.search(r'^INIT pid=1 reaped=\d+ adopted=\d+ state=running$', output, re.M) is not None,
            'PID 1 is not running: ' + output[-3000:])
    require(re.search(r'^console running pid=\d+ starts=\d+ status=\d+$', output, re.M) is not None,
            'normal init console is not supervised: ' + output[-3000:])


def wait_for_bus(guest: SerialGuest, timeout: float) -> str:
    deadline = time.monotonic() + timeout
    output = ''
    while time.monotonic() < deadline:
        status, output = shell(guest, call('ListNames'))
        if status == 0:
            require(re.search(r'^\s*string "org\.freedesktop\.DBus"\s*$', output, re.M) is not None,
                    'ListNames omitted the actual message bus: ' + output[-3000:])
            return output
        alive, _ = shell(guest, 'kill -0 "$dbus_daemon_pid" 2>/dev/null')
        require(alive == 0, 'upstream dbus-daemon exited before serving methods: ' + output[-3000:])
        checked(guest, 'sleep 1', 'wait for the actual D-Bus method reply')
    raise TestFailure('upstream D-Bus did not become ready: ' + output[-3000:])


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('kernel', nargs='?', type=Path, default=ROOT / 'build/kernel.elf')
    parser.add_argument('--archive', type=Path, default=ROOT / 'build/desktop/runtime.kar')
    parser.add_argument('--qemu', default=os.environ.get('QEMU', 'qemu-system-aarch64'))
    parser.add_argument('--timeout', type=float, default=180.0)
    parser.add_argument('--cycles', type=int, default=2)
    parser.add_argument('--trace', action='store_true')
    parser.add_argument('--log', type=Path, default=ROOT / 'build/dbus-uart.log')
    parser.add_argument('--report', type=Path, default=ROOT / 'build/dbus-report.json')
    args = parser.parse_args()
    report: dict = {'schema': 1, 'execution_environment': 'Kamome AArch64 EL0 under system QEMU',
                    'upstream_dbus_version': DBUS_VERSION, 'cycles': args.cycles,
                    'session_passed': False, 'result': 'failed', 'phases': {}}
    guest: SerialGuest | None = None
    daemon_started = False
    result = 1
    phase = 'inputs'
    try:
        require(args.timeout > 0 and args.cycles > 0, 'timeout and cycles must be positive')
        require(args.kernel.is_file() and args.archive.is_file(), 'kernel or desktop archive is missing')
        archive = str(args.archive.resolve())
        require(',' not in archive, 'QEMU loader archive path must not contain a comma')
        qemu = shutil.which(args.qemu)
        require(qemu is not None, 'QEMU is missing')
        report.update(kernel_sha256=sha256(args.kernel), archive_sha256=sha256(args.archive))
        bootargs = 'kamome.desktop=1' + (' kamome.trace=1' if args.trace else '')
        guest = SerialGuest([
            qemu, '-machine', 'virt,secure=off,virtualization=off,gic-version=2',
            '-cpu', 'cortex-a53', '-m', '3072M', '-smp', '1', '-display', 'none',
            '-monitor', 'none', '-serial', 'stdio', '-nic', 'none',
            '-global', 'virtio-mmio.force-legacy=false', '-device', 'virtio-rng-device',
            '-device', 'loader,file=' + archive + ',addr=0xc0000000,force-raw=on',
            '-append', bootargs, '-kernel', str(args.kernel.resolve()),
        ], b'/ # ', args.timeout)
        phase = 'normal-init'
        boot = guest.expect()
        require('Kamome 0.5' in boot and 'SELFTEST PASS' in boot and 'Kamome init: PID 1' in boot,
                'normal desktop-profile boot did not start the actual kernel and PID 1')
        check_init(guest)
        report['phases'][phase] = {'status': 'passed'}

        phase = 'upstream-version'
        output = checked(guest, '/usr/bin/dbus-daemon --version', 'run actual upstream dbus-daemon')
        require(re.search(r'\b' + re.escape(DBUS_VERSION) + r'\b', output) is not None,
                'daemon did not identify the pinned D-Bus version: ' + output[-3000:])
        checked(guest, 'test -x /usr/bin/dbus-send && test -x ' + AUTH_PROGRAM
                + ' && test -r /share/kamome/dbus-session.conf', 'locate real client and fixture assets')
        checked(guest, 'mkdir -p /run/kamome-dbus && chmod 700 /run/kamome-dbus && '
                'export DBUS_SESSION_BUS_ADDRESS=' + shlex.quote(BUS_ADDRESS), 'prepare private session directory')
        report['phases'][phase] = {'status': 'passed', 'output': output}
        previous_id: str | None = None
        for cycle in range(1, args.cycles + 1):
            phase = f'cycle-{cycle}:start'
            checked(guest, 'test ! -e ' + BUS_SOCKET, 'require no stale bus socket')
            output = checked(guest,
                '/usr/bin/dbus-daemon --config-file=/share/kamome/dbus-session.conf '
                '--nofork --nopidfile --nosyslog --print-address=1 --print-pid=1 >' + DAEMON_LOG
                + ' 2>&1 & dbus_daemon_pid=$!; printf "DBUS_DAEMON_PID:%s\\n" "$dbus_daemon_pid"; '
                'test "$dbus_daemon_pid" -gt 1 && kill -0 "$dbus_daemon_pid"', 'start the actual session daemon')
            daemon_started = True
            pids = re.findall(r'^DBUS_DAEMON_PID:(\d+)\s*$', output, re.M)
            require(len(pids) == 1, 'missing actual background daemon PID')
            daemon_pid = int(pids[0])
            names = wait_for_bus(guest, args.timeout)
            identifier = bus_id(checked(guest, call('GetId'), 'query real bus ID'))
            require(identifier == bus_id(checked(guest, call('GetId'), 'repeat real bus ID query')),
                    'bus ID changed without daemon restart')
            if previous_id is not None:
                require(identifier != previous_id, 'fresh daemon reused the previous bus ID')
            previous_id = identifier
            report['phases'][phase] = {'status': 'passed', 'pid': daemon_pid, 'bus_id': identifier, 'names': names}

            phase = f'cycle-{cycle}:authentication'
            output = checked(guest, AUTH_PROGRAM + ' ' + BUS_SOCKET, 'probe real daemon authentication')
            for marker in AUTH_MARKERS:
                require(marker in output.splitlines(), 'missing authentication result: ' + marker)
            peer = re.findall(r'^DBUS_AUTH_SERVER_PID=(\d+)\s*$', output, re.M)
            users = re.findall(r'^DBUS_AUTH_UID=(\d+)\s*$', output, re.M)
            require(len(peer) == 1 and int(peer[0]) == daemon_pid and users == ['0'],
                    'actual Unix peer credentials do not identify the session daemon/root client')
            report['phases'][phase] = {'status': 'passed', 'output': output}

            phase = f'cycle-{cycle}:client-credentials'
            uid_reply = checked(guest, call('GetConnectionUnixUser', 'string:org.kamome.CredentialsUID',
                sender='org.kamome.CredentialsUID'), 'query the actual authenticated client UID')
            require(single_uint32(uid_reply) == 0, 'bus did not return actual root client UID')
            query = call('GetConnectionUnixProcessID', 'string:org.kamome.CredentialsPID',
                         sender='org.kamome.CredentialsPID')
            pid_reply = checked(guest, query + ' >/tmp/kamome-dbus-client.log 2>&1 & '
                'dbus_client_pid=$!; wait "$dbus_client_pid"; dbus_client_status=$?; '
                'cat /tmp/kamome-dbus-client.log; printf "DBUS_CLIENT_PID:%s\\n" "$dbus_client_pid"; '
                'test "$dbus_client_status" -eq 0', 'compare a real dbus-send PID with its bus credentials')
            actual = re.findall(r'^DBUS_CLIENT_PID:(\d+)\s*$', pid_reply, re.M)
            require(len(actual) == 1 and single_uint32(pid_reply) == int(actual[0]),
                    'bus client PID differs from the process actually started by the guest shell')
            status, error = shell(guest, call('GetConnectionUnixUser', 'string:org.kamome.NoSuchConnection'))
            require(status != 0 and 'org.freedesktop.DBus.Error.NameHasNoOwner' in error,
                    'unknown connection did not produce the real bus error: ' + error[-3000:])
            report['phases'][phase] = {'status': 'passed', 'uid_reply': uid_reply, 'pid_reply': pid_reply}

            phase = f'cycle-{cycle}:shutdown'
            checked(guest, 'kill -TERM "$dbus_daemon_pid" && wait "$dbus_daemon_pid"',
                    'gracefully terminate and reap the real session daemon')
            daemon_started = False
            checked(guest, '! kill -0 "$dbus_daemon_pid" 2>/dev/null && test ! -e ' + BUS_SOCKET,
                    'verify daemon and listening socket were removed')
            daemon_output = checked(guest, 'cat ' + DAEMON_LOG, 'capture upstream daemon log')
            check_init(guest)
            report['phases'][phase] = {'status': 'passed', 'daemon_log': daemon_output}
            print(f'PASS D-Bus cycle {cycle}: real methods, identity, authentication rejection and clean shutdown', flush=True)

        phase = 'init-poweroff'
        guest.send(b'/bin/initctl poweroff\n')
        require(guest.wait_exit() == 0, 'PID 1 did not power off QEMU successfully')
        report['phases'][phase] = {'status': 'passed'}
        result = 0
    except (TestFailure, OSError, ValueError) as error:
        report['phases'][phase] = {'status': 'failed', 'reason': str(error)}
        print(f'FAIL D-Bus {phase}: {error}', file=sys.stderr, flush=True)
    finally:
        if guest is not None:
            if result != 0 and guest.process.poll() is None:
                try:
                    if daemon_started:
                        guest.command('kill -TERM "$dbus_daemon_pid" 2>/dev/null; wait "$dbus_daemon_pid"',
                                      timeout=min(args.timeout, 20.0))
                    guest.command('cat ' + DAEMON_LOG, timeout=min(args.timeout, 10.0))
                except (TestFailure, OSError):
                    pass
            guest.close()
            transcript = normalized(bytes(guest.transcript))
            args.log.parent.mkdir(parents=True, exist_ok=True)
            args.log.write_text(transcript, encoding='utf-8')
            events = [line for line in transcript.splitlines()
                      if re.match(r'^(?:USER FAULT\b|OOM:|(?:KERNEL )?PANIC\b|KERNEL EXCEPTION\b)',
                                  line, re.IGNORECASE)]
            report['unexpected_kernel_events'] = events
            if events:
                result = 1
                print('FAIL unexpected kernel events in complete D-Bus UART:\n' + '\n'.join(events),
                      file=sys.stderr, flush=True)
        report['session_passed'] = result == 0
        report['result'] = 'upstream_session_bus_passed' if result == 0 else 'failed'
        args.report.parent.mkdir(parents=True, exist_ok=True)
        args.report.write_text(json.dumps(report, indent=2) + '\n')
    if result == 0:
        print('ALL UPSTREAM DBUS SESSION TESTS PASSED', flush=True)
    return result


if __name__ == '__main__':
    raise SystemExit(main())
