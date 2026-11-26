#!/usr/bin/env python3
"""Accept a real upstream Plasma session on Kamome's normal PID 1.

This test deliberately fails until KWin, plasmashell, their D-Bus APIs, real
virtio input and the drawn launcher all work. A wrapper marker or a nonblank
frame alone is insufficient. It changes no Plasma configuration.

The read-only scripting API is documented at
https://develop.kde.org/docs/plasma/scripting/api/ . The pinned implementations
used here are plasma-workspace/v6.3.6/shell/{shellcorona.cpp,scripting/widget.cpp}
and kwin/v6.3.6/src/{org.kde.KWin.xml,dbusinterface.cpp} in the official KDE
repositories. Widget geometry is panel-local; queryWindowInfo supplies the
actual KWin dock frame, including the upstream floating-panel placement.
"""
from __future__ import annotations

import argparse
from collections import Counter
import hashlib
import json
import math
import os
from pathlib import Path
import re
import shlex
import shutil
import sys
import tempfile
import time
from urllib.parse import unquote

from test_desktop import DesktopGuest, click, marker_text, unexpected_kernel_events
from test_graphics import QMP, pixels
from test_qemu import SerialGuest, TestFailure, normalized, require

ROOT = Path(__file__).resolve().parent.parent
PLASMA_VERSION = KWIN_VERSION = '6.3.6'
SESSION_LOG = '/tmp/kamome-plasma-session.log'
LAUNCHERS = {'org.kde.plasma.kickoff', 'org.kde.plasma.kicker'}

class PlasmaGuest(DesktopGuest):
    """Abort acceptance on real kernel events, preserving UART for diagnostics."""
    watch_kernel_events = True
    kernel_scan_start = 0
    command_pending = False

    def receive(self, timeout: float) -> None:
        super().receive(timeout)
        if not self.watch_kernel_events:
            return
        completed = self.transcript.rfind(b'\n') + 1
        if completed > self.kernel_scan_start:
            chunk = normalized(bytes(self.transcript[self.kernel_scan_start:completed]))
            self.kernel_scan_start = completed
            events = unexpected_kernel_events(chunk)
            require(not events, 'unexpected kernel event during Plasma acceptance: ' + repr(events))

    def command(self, line: str, *, timeout: float | None = None) -> str:
        self.command_pending = True
        output = super().command(line, timeout=timeout)
        self.command_pending = False
        return output


class PlasmaNotReady(TestFailure):
    """Only a real initial evaluateScript reply timeout is retryable."""


# Keep the complete dbus-send string argument below the kernel's 1024-byte
# exec string limit. Percent encoding avoids dbus-send's quoted-string format
# being mistaken for JSON escaping. No containment or widget is created here.
STATE_SCRIPT = (
    'var ds=desktops(),ps=panels(),ss=[],d=[],p=[];'
    'for(var i=0;i<screenCount;i++){var r=screenGeometry(i);ss.push([r.x,r.y,r.width,r.height]);}'
    'function ws(c){var a=[];for(var j=0;j<c.widgetIds.length;j++){'
    'var w=c.widgetById(c.widgetIds[j]);a.push({id:w.id,type:w.type,geometry:w.geometry});}return a;}'
    'for(var i=0;i<ds.length;i++)d.push({id:ds[i].id,type:ds[i].type,screen:ds[i].screen,widgets:ws(ds[i])});'
    'for(var i=0;i<ps.length;i++){var c=ps[i];p.push({id:c.id,type:c.type,screen:c.screen,'
    'location:c.location,length:c.length,height:c.height,alignment:c.alignment,offset:c.offset,'
    'lengthMode:c.lengthMode,hiding:c.hiding,floating:c.floating,widgets:ws(c)});}'
    'print("KAMOME_PLASMA_STATE:"+encodeURIComponent(JSON.stringify('
    '{version:applicationVersion,screens:ss,desktops:d,panels:p})));'
)


def sha256(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open('rb') as stream:
        for block in iter(lambda: stream.read(1024 * 1024), b''):
            digest.update(block)
    return digest.hexdigest()


def shell(guest: SerialGuest, command: str, timeout: float | None = None) -> tuple[int, str]:
    request = command + "; printf '\\nPLASMA_COMMAND_RC:%s\\n' $?"
    # ASH's enabled line editor accepts 1023 bytes, less than the kernel TTY
    # buffer. Include our status suffix so a long script cannot be truncated.
    require(len(request.encode('ascii')) <= 1023, 'guest command exceeds the ASH line-editor bound')
    output = marker_text(guest.command(request, timeout=timeout))
    matches = re.findall(r'^PLASMA_COMMAND_RC:(\d+)\s*$', output, re.M)
    require(len(matches) == 1, 'missing or ambiguous guest status: ' + output[-4000:])
    return int(matches[0]), output


def checked(guest: SerialGuest, command: str, label: str) -> str:
    status, output = shell(guest, command)
    require(status == 0, f'{label} exited {status}: {output[-6000:]}')
    return output


def pump(guest: SerialGuest, seconds: float) -> None:
    deadline = time.monotonic() + seconds
    while time.monotonic() < deadline:
        require(not guest.eof, 'QEMU exited during desktop interaction')
        guest.receive(min(0.1, deadline - time.monotonic()))


class Pointer:
    """Track the real relative mouse after one initial clamp during selection.

    Repeatedly clamping to a screen corner could activate a KWin hot corner.
    The first move occurs while KWin's window-selection input grab is active;
    subsequent moves go directly between the known actual coordinates.
    """

    def __init__(self, guest: SerialGuest, qmp: QMP):
        self.guest, self.qmp = guest, qmp
        self.position: tuple[int, int] | None = None

    def move(self, x: int, y: int) -> None:
        require(0 <= x < 1024 and 0 <= y < 768, 'requested mouse location is outside the output')
        deltas = []
        if self.position is None:
            deltas.append((-32767, -32767))
            self.position = (0, 0)
        deltas.append((x - self.position[0], y - self.position[1]))
        for dx, dy in deltas:
            self.qmp.execute('input-send-event', {'events': [
                {'type': 'rel', 'data': {'axis': 'x', 'value': dx}},
                {'type': 'rel', 'data': {'axis': 'y', 'value': dy}},
            ]})
            pump(self.guest, 0.1)
        self.position = (x, y)


def dbus(destination: str, path: str, member: str, *arguments: str) -> str:
    return ('/usr/bin/dbus-send --bus="$DBUS_SESSION_BUS_ADDRESS" --type=method_call '
            '--print-reply --reply-timeout=15000 --dest=' + shlex.quote(destination) + ' '
            + shlex.quote(path) + ' ' + shlex.quote(member)
            + ''.join(' ' + shlex.quote(value) for value in arguments))


def owner_pid(guest: SerialGuest, name: str, timeout: float | None = None) -> tuple[int, str]:
    status, output = shell(guest, dbus('org.freedesktop.DBus', '/org/freedesktop/DBus',
                                      'org.freedesktop.DBus.GetConnectionUnixProcessID', 'string:' + name),
                           timeout=timeout)
    if status:
        return 0, output
    values = re.findall(r'^\s*uint32 (\d+)\s*$', output, re.M)
    require(len(values) == 1 and int(values[0]) > 1, 'invalid live D-Bus owner PID: ' + output[-3000:])
    return int(values[0]), output


def check_init(guest: SerialGuest) -> None:
    output = checked(guest, '/bin/initctl status', 'query actual init')
    require(re.search(r'^INIT pid=1 reaped=\d+ adopted=\d+ state=running$', output, re.M) is not None,
            'normal PID 1 is not running: ' + output[-3000:])
    require(re.search(r'^console running pid=\d+ starts=\d+ status=\d+$', output, re.M) is not None,
            'normal init console is not supervised: ' + output[-3000:])


def wait_for_session(guest: SerialGuest, wrapper: int, state: str) -> dict[str, int]:
    deadline = time.monotonic() + guest.timeout
    roles = ('wrapper', 'compositor', 'dbus', 'kwin', 'client')
    last = ''
    while time.monotonic() < deadline:
        alive, last = shell(guest, f'kill -0 {wrapper} 2>/dev/null && test ! -f {state}/exit.status')
        require(alive == 0, 'desktop wrapper exited before the live Plasma session was ready')
        files, _ = shell(guest, ' && '.join(f'test -s {state}/{role}.pid' for role in roles)
                         + f' && test -s {state}/bus.address')
        if files:
            pump(guest, 0.5)
            continue
        output = checked(guest, f'for role in {" ".join(roles)}; do '
                         f'printf "PLASMA_ROLE:%s:" "$role"; cat {state}/"$role".pid; done',
                         'read actual session PID files')
        pids = {role: int(pid) for role, pid in re.findall(r'^PLASMA_ROLE:(\w+):(\d+)\s*$', output, re.M)}
        require(set(pids) == set(roles) and all(pid > 1 for pid in pids.values()), 'invalid session PID files')
        require(pids['wrapper'] == wrapper and len(set(pids.values())) == len(pids),
                'session PID files do not identify distinct real processes')
        output = checked(guest, f'export DBUS_SESSION_BUS_ADDRESS="$(cat {state}/bus.address)"; '
                         'printf "PLASMA_BUS:%s\\n" "$DBUS_SESSION_BUS_ADDRESS"', 'read actual bus address')
        require(re.search(r'^PLASMA_BUS:unix:path=/run/user/0/kamome-desktop-bus$', output, re.M) is not None,
                'wrapper did not provide its private session bus address')
        kwin, last = owner_pid(guest, 'org.kde.KWin')
        plasma, last = owner_pid(guest, 'org.kde.plasmashell')
        if not kwin or not plasma:
            pump(guest, 0.5)
            continue
        require(kwin == pids['kwin'] and plasma == pids['client'],
                'session bus owners differ from the real KWin/plasmashell child PIDs')
        expected = {'compositor': 'kamome-native-compositor', 'dbus': 'dbus-daemon',
                    'kwin': 'kwin_wayland', 'client': 'plasmashell'}
        for role, executable in expected.items():
            path = f'/proc/{pids[role]}/exe'
            # The pinned BusyBox supplies ls, but does not enable its readlink
            # applet. Long symlink output still queries the actual proc magic
            # link; require the precise process path and target, not a basename.
            output = checked(guest, f'kill -0 {pids[role]} && ls -ld {path}',
                             'inspect live ' + role + ' executable')
            require(re.search(r'^l[^\n]*\s' + re.escape(path) + r' -> '
                              + re.escape('/usr/bin/' + executable) + r'\s*$', output, re.M) is not None,
                    f'{role} did not exec the expected upstream/native ELF: {output[-3000:]}')
        return pids
    raise TestFailure('session bus did not acquire real KWin and Plasma owners: ' + last[-4000:])


def plasma_state(guest: SerialGuest, timeout: float | None = None) -> dict:
    require(len(('string:' + STATE_SCRIPT).encode('ascii')) < 1024, 'Plasma script exceeds exec string capacity')
    status, output = shell(guest, dbus('org.kde.plasmashell', '/PlasmaShell',
                          'org.kde.PlasmaShell.evaluateScript', 'string:' + STATE_SCRIPT), timeout=timeout)
    if status:
        # Name ownership precedes Corona initialization and the GUI event loop
        # upstream. Only the initial reply timeout can be retried; a recipient
        # disconnect or another D-Bus/JavaScript error remains a failure.
        if re.search(r'^Error org\.freedesktop\.DBus\.Error\.NoReply: Did not receive a reply\.', output, re.M):
            raise PlasmaNotReady(output)
        raise TestFailure(f'enumerate real Plasma objects exited {status}: {output[-6000:]}')
    values = re.findall(r'^\s*string "KAMOME_PLASMA_STATE:([^"\n]+)"\s*$', output, re.M)
    require(len(values) == 1, 'evaluateScript did not return exactly one real state document: ' + output[-4000:])
    result = json.loads(unquote(values[0]))
    require(isinstance(result, dict), 'invalid Plasma state document')
    require(result.get('version') == PLASMA_VERSION, 'the pinned upstream Plasma version is not running')
    return result


def geometry(value: dict) -> tuple[float, float, float, float]:
    result = tuple(float(value[key]) for key in ('x', 'y', 'width', 'height'))
    require(all(math.isfinite(number) for number in result) and result[2] > 0 and result[3] > 0,
            'invalid actual widget/window geometry')
    return result


def wait_for_desktop(guest: SerialGuest, pids: dict[str, int], readiness: dict) -> tuple[dict, dict, dict]:
    deadline = time.monotonic() + guest.timeout
    started = time.monotonic()
    script_responded = False
    readiness.update(no_reply_retries=0, original_pids=dict(pids))
    state: dict = {}
    while time.monotonic() < deadline:
        events = unexpected_kernel_events(normalized(bytes(guest.transcript)))
        require(not events, 'unexpected kernel event while waiting for Plasma: ' + repr(events))
        try:
            state = plasma_state(guest, timeout=max(0.001, deadline - time.monotonic()))
            script_responded = True
        except PlasmaNotReady as error:
            require(not script_responded,
                    'Plasma stopped answering scripts after its first successful response: ' + str(error)[-4000:])
            for name, role in (('org.kde.KWin', 'kwin'), ('org.kde.plasmashell', 'client')):
                remaining = deadline - time.monotonic()
                require(remaining > 0, 'Plasma script readiness deadline expired')
                pid, output = owner_pid(guest, name, timeout=remaining)
                require(pid == pids[role], 'desktop owner changed during startup: ' + output[-3000:])
            remaining = deadline - time.monotonic()
            require(remaining > 0, 'Plasma script readiness deadline expired')
            status, output = shell(guest, ' && '.join(f'kill -0 {pid}' for pid in pids.values()), timeout=remaining)
            require(status == 0, 'a known desktop process exited during startup: ' + output[-3000:])
            readiness['no_reply_retries'] += 1
            print('WAIT actual Plasma script readiness; unchanged owners and processes; '
                  f'timeout retry={readiness["no_reply_retries"]}', flush=True)
            pump(guest, min(0.5, max(0.0, deadline - time.monotonic())))
            continue
        if state.get('desktops') and state.get('screens'):
            require(all(isinstance(item.get('id'), int) and item['id'] > 0
                        and isinstance(item.get('type'), str) and item['type']
                        for item in state['desktops']), 'Plasma returned invalid actual desktop objects')
            for panel in state.get('panels', []):
                if panel.get('hiding') != 'none':
                    continue
                for widget in panel.get('widgets', []):
                    rect = widget.get('geometry')
                    if (widget.get('type') in LAUNCHERS and isinstance(rect, dict)
                            and rect.get('width', 0) > 0 and rect.get('height', 0) > 0):
                        geometry(rect)
                        require(isinstance(panel.get('id'), int) and panel['id'] > 0
                                and isinstance(widget.get('id'), int) and widget['id'] > 0,
                                'Plasma returned invalid actual panel/applet IDs')
                        readiness['elapsed_seconds'] = time.monotonic() - started
                        readiness['script_responded'] = True
                        return state, panel, widget
        pump(guest, min(0.5, max(0.0, deadline - time.monotonic())))
    raise TestFailure('live Plasma has no visible desktop/panel/launcher geometry: ' + json.dumps(state))


def variant_number(output: str, key: str) -> float:
    matches = re.findall(r'string "' + re.escape(key) + r'"\s+variant\s+'
                         r'(?:double|int32|uint32|int64|uint64) ([+-]?[\d.]+(?:[eE][+-]?\d+)?)', output)
    require(len(matches) == 1, 'missing KWin window property ' + key + ': ' + output[-3000:])
    value = float(matches[0])
    require(math.isfinite(value), 'nonfinite KWin window geometry')
    return value


def panel_probe(panel: dict, widget: dict, screen: list) -> tuple[int, int]:
    """Select the panel for KWin's inspector; this click never activates it.

    The panel's content midpoint is inside its dock even with floating padding.
    All acceptance clicks below use KWin's returned frame, not this probe.
    """
    sx, sy, sw, sh = map(float, screen)
    x, y, w, h = geometry(widget['geometry'])
    horizontal = panel['location'] in ('top', 'bottom')
    extent = sw if horizontal else sh
    length = min(extent, float(panel['length']))
    offset = float(panel['offset']) if panel.get('lengthMode') == 'custom' else 0.0
    alignment = panel['alignment']
    center = (extent / 2 + offset if alignment == 'center' else
              extent - offset - length / 2 if alignment == 'right' else offset + length / 2)
    # Upstream floating panels pad the compact applet on both sides. Mirroring
    # its local cross-axis midpoint selects the interior of the opposite edge.
    if panel['location'] == 'bottom':
        return round(sx + center), round(sy + sh - (y + h / 2))
    if panel['location'] == 'top':
        return round(sx + center), round(sy + y + h / 2)
    if panel['location'] == 'right':
        return round(sx + sw - (x + w / 2)), round(sy + center)
    require(panel['location'] == 'left', 'unsupported actual panel edge')
    return round(sx + x + w / 2), round(sy + center)


def inspect_panel(guest: SerialGuest, qmp: QMP, pointer: Pointer, state_dir: str,
                  state: dict, panel: dict, widget: dict) -> dict:
    require(state.get('screens') == [[0, 0, 1024, 768]], 'the acceptance session requires one real 1024x768 output')
    require(panel.get('screen') == 0, 'launcher panel is not on the real output')
    probe = panel_probe(panel, widget, state['screens'][0])
    require(0 <= probe[0] < 1024 and 0 <= probe[1] < 768, 'panel inspection point is off screen')
    query = dbus('org.kde.KWin', '/KWin', 'org.kde.KWin.queryWindowInfo')
    checked(guest, query + f' > {state_dir}/panel-window.txt 2>&1 & '
            'plasma_query_pid=$!; kill -0 "$plasma_query_pid"', 'start actual KWin window inspection')
    pump(guest, 1.0)
    pointer.move(*probe)
    click(qmp, guest)
    output = checked(guest, 'wait "$plasma_query_pid"; plasma_query_rc=$?; '
                     f'cat {state_dir}/panel-window.txt; test "$plasma_query_rc" -eq 0',
                     'complete actual KWin window inspection')
    frame = {key: variant_number(output, key) for key in ('x', 'y', 'width', 'height', 'type')}
    require(frame['type'] == 2, 'the selected surface is not a real NET::Dock panel: ' + output[-4000:])
    require(re.search(r'string "(?:desktopFile|resourceClass)"\s+variant\s+'
                      r'(?:string|array of bytes) "(?:org\.kde\.)?plasmashell"', output) is not None,
            'KWin did not attribute the dock surface to plasmashell: ' + output[-4000:])
    uuid = re.findall(r'string "uuid"\s+variant\s+string "([^"\n]+)"', output)
    require(len(uuid) == 1, 'KWin did not identify the real panel window')
    frame['uuid'] = uuid[0]
    frame['inspection_point'] = list(probe)
    fx, fy, fw, fh = geometry(frame)
    wx, wy, ww, wh = geometry(widget['geometry'])
    require(0 <= fx < 1024 and 0 <= fy < 768 and fx + fw <= 1024 and fy + fh <= 768,
            'actual panel frame is outside the scanout')
    require(0 <= wx and 0 <= wy and wx + ww <= fw and wy + wh <= fh,
            'actual launcher geometry does not fit the actual KWin panel frame')
    frame['launcher_point'] = [round(fx + wx + ww / 2), round(fy + wy + wh / 2)]
    return frame


def changed_pixels(first: bytes, second: bytes, width: int, region: tuple[int, int, int, int]) -> int:
    require(len(first) == len(second), 'scanout size changed during interaction')
    x0, y0, x1, y1 = region
    result = 0
    for y in range(y0, y1):
        for index in range((y * width + x0) * 3, (y * width + x1) * 3, 3):
            if (abs(first[index] - second[index]) > 12 or abs(first[index + 1] - second[index + 1]) > 12
                    or abs(first[index + 2] - second[index + 2]) > 12):
                result += 1
    return result


def desktop_region(frame: dict, edge: str) -> tuple[int, int, int, int]:
    # Exclude the panel clock and edge shadows, retaining the actual popup area.
    if edge == 'bottom':
        region = (8, 8, 1016, math.floor(frame['y']) - 8)
    elif edge == 'top':
        region = (8, math.ceil(frame['y'] + frame['height']) + 8, 1016, 760)
    elif edge == 'left':
        region = (math.ceil(frame['x'] + frame['width']) + 8, 8, 1016, 760)
    else:
        require(edge == 'right', 'unsupported panel location')
        region = (8, 8, math.floor(frame['x']) - 8, 760)
    require((region[2] - region[0]) * (region[3] - region[1]) > 300000, 'desktop comparison region is too small')
    return region


def desktop_render_state(rgb: bytes, width: int, region: tuple[int, int, int, int]) -> dict:
    """Require the pinned wallpaper in the desktop region, excluding panel text.

    Plasma's upstream StaticImageComponent loads asynchronously. Stable black
    frames and a painted panel can precede its actual wallpaper. Apply the
    existing color/dominance limits to this region and require drawn coverage
    before accepting the baseline; do not guess readiness from elapsed time.
    """
    require(width > 0 and len(rgb) % (width * 3) == 0, 'invalid scanout pixel buffer')
    x0, y0, x1, y1 = region
    require(0 <= x0 < x1 <= width and 0 <= y0 < y1 <= len(rgb) // (width * 3),
            'desktop region is outside the actual scanout')
    selected = b''.join(rgb[(y * width + x0) * 3:(y * width + x1) * 3] for y in range(y0, y1))
    colors = Counter(zip(selected[0::3], selected[1::3], selected[2::3]))
    total = (x1 - x0) * (y1 - y0)
    dominant = max(colors.values())
    near_black = sum(count for color, count in colors.items() if max(color) <= 12)
    ready = len(colors) >= 32 and dominant * 100 < total * 98 and (total - near_black) * 100 > total * 98
    return {'ready': ready, 'region': list(region), 'pixels': total, 'colors': len(colors),
            'dominant_pixels': dominant, 'near_black_pixels': near_black}


def capture_stable(guest: SerialGuest, qmp: QMP, path: Path, region: tuple[int, int, int, int],
                   reference: bytes | None = None, minimum_change: int = 0,
                   maximum_change: int | None = None, require_drawn_desktop: bool = False) -> bytes:
    path.parent.mkdir(parents=True, exist_ok=True)
    deadline = time.monotonic() + min(30.0, guest.timeout)
    previous: bytes | None = None
    stable = 0
    last_change = None
    render_state = None
    while time.monotonic() < deadline:
        pump(guest, 0.35)
        path.unlink(missing_ok=True)
        qmp.execute('screendump', {'filename': str(path.resolve())})
        width, height, rgb = pixels(path)
        require((width, height) == (1024, 768), 'QMP did not capture the actual expected scanout')
        if require_drawn_desktop:
            render_state = desktop_render_state(rgb, width, region)
        if reference is not None:
            last_change = changed_pixels(reference, rgb, width, region)
        matches = (reference is None or (last_change >= minimum_change
                   and (maximum_change is None or last_change <= maximum_change)))
        matches = matches and (render_state is None or render_state['ready'])
        if matches and previous is not None and changed_pixels(previous, rgb, width, region) <= 64:
            stable += 1
            if stable >= 2:
                return rgb
        else:
            stable = 0
        previous = rgb
    raise TestFailure(f'scanout did not settle with the required drawn state: changed={last_change}, '
                      f'required={minimum_change}..{maximum_change}, screenshot={path}, render={render_state}')


def process_snapshot(guest: SerialGuest, label: str, timeout: float | None = None) -> set[int]:
    """Inventory /proc without creating an ls/cat/command-substitution child."""
    require(label in ('before', 'after'), 'invalid process snapshot label')
    command = (f"printf 'PLASMA_PROCESS_SET_BEGIN:{label}\\n'; "
               'for plasma_proc in /proc/[0-9]*; do '
               'plasma_pid=${plasma_proc##*/}; '
               'case "$plasma_pid" in \'\'|*[!0-9]*) continue;; esac; '
               'test -d "$plasma_proc" || continue; '
               f"printf 'PLASMA_PROCESS_SET:{label}:%s\\n' \"$plasma_pid\"; done; "
               f"printf 'PLASMA_PROCESS_SET_END:{label}\\n'")
    status, output = shell(guest, command, timeout=timeout)
    require(status == 0, 'process snapshot failed: ' + output[-4000:])
    sections = re.findall(r'^PLASMA_PROCESS_SET_BEGIN:' + label + r'\n(.*?)'
                          r'^PLASMA_PROCESS_SET_END:' + label + r'$', output, re.M | re.S)
    require(len(sections) == 1, 'missing or ambiguous complete process snapshot')
    lines = sections[0].splitlines()
    entries = re.findall(r'^PLASMA_PROCESS_SET:' + label + r':([1-9][0-9]*)$', sections[0], re.M)
    values = [int(value) for value in entries]
    require(len(values) == len(lines) and len(set(values)) == len(values) and 1 in values,
            'invalid numeric process snapshot: ' + sections[0])
    return set(values)


def wait_for_process_baseline(guest: SerialGuest, baseline: set[int], evidence: dict) -> set[int]:
    deadline = time.monotonic() + 10
    final: set[int] = set()
    while time.monotonic() < deadline:
        final = process_snapshot(guest, 'after', timeout=max(0.001, deadline - time.monotonic()))
        evidence['final'] = sorted(final)
        evidence['remaining'] = sorted(final - baseline)
        evidence['missing'] = sorted(baseline - final)
        if final == baseline:
            return final
        pump(guest, min(0.25, max(0.0, deadline - time.monotonic())))
    raise TestFailure('session process inventory did not return to the exact baseline: '
                      f'remaining={sorted(final - baseline)}, missing={sorted(baseline - final)}')


def _service_cleanup_evidence(output: str, pids: dict[str, int], role: str, executable: str) -> dict:
    """Validate a real activated service; it is not a waitable wrapper child."""
    require(not re.search(r'^KAMOME_DESKTOP_SERVICE_ERROR role=' + role + r'\b', output, re.M),
            role + ' cleanup reported an error')
    require(not re.search(r'^KAMOME_DESKTOP_REAP role=(?:' + role + '|' + re.escape(Path(executable).name)
                          + r')\b', output, re.M), role + ' cannot claim a non-child wait status')

    def markers(tag: str, suffix: str) -> list:
        prefix = r'^KAMOME_DESKTOP_SERVICE' + tag + ' role=' + role
        parsed = list(re.finditer(prefix + suffix + '$', output, re.M))
        require(len(parsed) == len(re.findall(prefix + r'\b.*$', output, re.M)),
                role + ' has malformed service evidence')
        return parsed

    identity = r' owner=(:[0-9]+\.[0-9]+) pid=([1-9][0-9]*)'
    identities = markers('', identity)
    requests = markers('_QUIT', identity + r' request_status=0')
    departures = markers('_GONE', identity)
    absent = markers('_ABSENT', r' reason=no-owner-and-no-process')
    positions = []
    for main_role in ('kwin', 'compositor', 'dbus'):
        found = re.search(r'^KAMOME_DESKTOP_REAP role=' + main_role + ' pid=' + str(pids[main_role])
                          + r' status=(?:0|143)$', output, re.M)
        require(found is not None, role + ' cleanup lacks the actual ' + main_role + ' lifecycle boundary')
        positions.append(found.start())
    kwin, compositor, bus = positions
    if absent:
        require(len(absent) == 1 and not identities and not requests and not departures,
                'ambiguous ' + role + ' absence evidence')
        require(kwin < absent[0].start() < compositor < bus,
                role + ' absence was not verified while its display and bus were alive')
        return {'state': 'no-owner-and-no-process', 'activated_for_cleanup': False}
    require(len(identities) == len(requests) == len(departures) == 1
            and identities[0].groups() == requests[0].groups() == departures[0].groups(),
            'missing or inconsistent ' + role + ' owner, successful quit request or process absence')
    owner, text_pid = identities[0].groups()
    pid = int(text_pid)
    require(pid > 1 and pid not in pids.values(), role + ' PID aliases a main session role')
    require(re.search(r'^l[^\n]*\s/proc/' + text_pid + r'/exe -> ' + re.escape(executable) + r'\s*$',
                      output, re.M) is not None, role + ' executable was not verified through proc')
    require(kwin < identities[0].start() < requests[0].start() < departures[0].start() < compositor < bus,
            role + ' was not stopped while its real native display and bus remained alive')
    return {'state': 'normal-quit-and-absent', 'owner': owner, 'pid': pid,
            'executable': executable, 'request_status': 0,
            'process_absent': True, 'activated_for_cleanup': False}


def activitymanager_cleanup_evidence(output: str, pids: dict[str, int]) -> dict:
    return _service_cleanup_evidence(output, pids, 'activitymanager', '/usr/lib/libexec/kactivitymanagerd')


def kded_cleanup_evidence(output: str, pids: dict[str, int]) -> dict:
    return _service_cleanup_evidence(output, pids, 'kded', '/usr/bin/kded6')


def desktop_services_cleanup_evidence(output: str, pids: dict[str, int]) -> dict:
    services = {'activitymanager_cleanup': activitymanager_cleanup_evidence(output, pids),
                'kded_cleanup': kded_cleanup_evidence(output, pids)}
    actual = [service for service in services.values() if service['state'] == 'normal-quit-and-absent']
    require(len({service['pid'] for service in actual}) == len(actual)
            and len({service['owner'] for service in actual}) == len(actual),
            'activated desktop services alias the same process or bus owner')
    first = 'KAMOME_DESKTOP_SERVICE_' + ('GONE' if services['activitymanager_cleanup']['state'] == 'normal-quit-and-absent'
                                       else 'ABSENT') + ' role=activitymanager '
    second = ('KAMOME_DESKTOP_SERVICE' if services['kded_cleanup']['state'] == 'normal-quit-and-absent'
              else 'KAMOME_DESKTOP_SERVICE_ABSENT') + ' role=kded '
    require(output.index(first) < output.index(second), 'KDED cleanup preceded ActivityManager cleanup')
    return services


def plasma_desktop_errors(output: str) -> list[str]:
    """Reject the observed desktop worker failure, not optional service warnings."""
    pattern = r"kf\.kio\.core:\s+couldn't create worker:|Unknown protocol ['\"]desktop['\"]"
    return [line for line in marker_text(output).splitlines() if re.search(pattern, line)]


def stop_session(guest: SerialGuest, wrapper: int, state_dir: str, pids: dict[str, int]) -> str:
    output = checked(guest, f'kill -TERM {wrapper}; wait {wrapper}; plasma_stop_rc=$?; '
                     'printf "PLASMA_WRAPPER_STATUS:%s\\n" "$plasma_stop_rc"; '
                     f'cat {SESSION_LOG}; test "$plasma_stop_rc" -eq 0', 'stop and wait for the actual session')
    require(re.search(r'^PLASMA_WRAPPER_STATUS:0$', output, re.M) is not None,
            'session wrapper did not return zero after the requested stop')
    require(re.search(r'^KAMOME_DESKTOP_SESSION_EXIT mode=plasma status=0$', output, re.M) is not None,
            'actual wrapper did not complete orderly Plasma teardown')
    for role in ('kwin', 'compositor', 'dbus'):
        statuses = re.findall(r'^KAMOME_DESKTOP_REAP role=' + role + r' pid=' + str(pids[role])
                              + r' status=(\d+)$', output, re.M)
        require(bool(statuses) and all(int(status) in (0, 143) for status in statuses),
                'missing or abnormal actual wait status for ' + role)
    checked(guest, f'test "$(cat {state_dir}/exit.status)" = 0', 'read actual session exit status')
    deadline = time.monotonic() + 10
    while time.monotonic() < deadline:
        status, _ = shell(guest, ' && '.join(f'test ! -d /proc/{pid}' for pid in pids.values()))
        if status == 0:
            return output
        pump(guest, 0.25)
    raise TestFailure('known session processes survived wrapper teardown or remained unreaped: ' + str(pids))


def failure_register_samples(guest: PlasmaGuest, qmp: QMP, log_path: Path) -> dict:
    """Read the running single CPU without stopping or changing guest state."""
    capture: dict = {'available': False, 'requested_samples': 5, 'samples': [],
                     'note': 'Raw running-CPU samples; neither process identity nor EL0 is assumed.'}
    original_timeout = qmp.timeout
    qmp.timeout = min(original_timeout, 2.0)
    try:
        commands = qmp.execute('query-commands')
        require(isinstance(commands, list), 'QMP query-commands did not return a list')
        capture['available'] = any(isinstance(item, dict) and item.get('name') == 'human-monitor-command'
                                   for item in commands)
        if not capture['available']:
            capture['unavailable_reason'] = 'human-monitor-command is not advertised by this QEMU'
        else:
            for index in range(5):
                sample = {'index': index, 'started_monotonic': time.monotonic(),
                          'started_unix': time.time()}
                capture['samples'].append(sample)
                try:
                    sample['raw'] = qmp.execute('human-monitor-command', {'command-line': 'info registers'})
                    require(isinstance(sample['raw'], str), 'info registers did not return text')
                except (TestFailure, OSError, ValueError) as error:
                    sample['error'] = str(error)
                    # A timed-out reply could still be pending. Do not issue
                    # another command and desynchronize this one QMP channel.
                    break
                finally:
                    sample['completed_monotonic'] = time.monotonic()
                if index != 4:
                    pump(guest, 0.2)
    except (TestFailure, OSError, ValueError) as error:
        capture['error'] = str(error)
    finally:
        qmp.timeout = original_timeout
    path = log_path.with_name(log_path.stem + '-registers.json')
    path.write_text(json.dumps(capture, indent=2) + '\n', encoding='utf-8')
    return {'path': str(path), 'sha256': sha256(path), 'available': capture['available'],
            'completed_samples': sum('raw' in sample and 'error' not in sample for sample in capture['samples'])}


def failure_task_stats(output: str, client_pid: int) -> dict[str, dict]:
    """Decode only actual stat rows inside the diagnostic task delimiters."""
    rows: dict[str, dict] = {}
    current = 0
    task_list = False
    for line in marker_text(output).splitlines():
        if line == 'PLASMA_FAILURE_TASKS_BEGIN':
            task_list = True
            continue
        if line == 'PLASMA_FAILURE_TASKS_END':
            task_list = False
            continue
        begin = re.fullmatch(r'PLASMA_FAILURE_TASK_BEGIN:(\d+)', line)
        if begin:
            current = int(begin[1])
            continue
        if line.startswith('PLASMA_FAILURE_TASK_END:'):
            current = 0
            continue
        stat = re.fullmatch(r'(\d+) \((.*)\) (.+)', line)
        if stat is None or not (task_list or current == int(stat[1])):
            continue
        tid = int(stat[1])
        fields = stat[3].split()
        if len(fields) < 20 or any(not fields[index].isdigit() for index in (11, 12, 19)):
            continue
        rows[str(tid)] = {'state': fields[0], 'user_ticks': int(fields[11]),
                              'system_ticks': int(fields[12]), 'start_ticks': int(fields[19]),
                              'accounting': 'thread-group' if tid == client_pid else 'thread'}
    return rows


def failure_client_tasks(guest: PlasmaGuest, client_pid: int, log_path: Path) -> dict:
    """Preserve short real task samples before attempting the much longer maps."""
    capture: dict = {'pid': client_pid, 'samples': [], 'cpu_deltas': {},
                     'counter_unit': 'proc stat ticks',
                     'note': 'Current proc ABI reports group CPU totals for the leader TID.'}
    path = log_path.with_name(log_path.stem + '-client.txt')
    path.write_text('', encoding='utf-8')
    for index in range(2):
        command = f'echo PLASMA_FAILURE_CLIENT_BEGIN:{client_pid}:{index}; '
        # One real cat process reads all matching stat nodes. Repeated forks
        # for each thread made the previous failure capture unnecessarily slow.
        command += ('echo PLASMA_FAILURE_TASKS_BEGIN; '
                    f'cat /proc/{client_pid}/task/[0-9]*/stat; '
                    'echo PLASMA_FAILURE_TASKS_END; ')
        if index == 0:
            command += f'cat /proc/{client_pid}/task/[0-9]*/status; '
        command += f'echo PLASMA_FAILURE_CLIENT_END:{client_pid}:{index}'
        require(len(command.encode('ascii')) <= 1023, 'client diagnostic command exceeds ASH limit')
        started = time.monotonic()
        transcript_start = len(guest.transcript)
        try:
            output = guest.command(command, timeout=min(20.0, guest.timeout))
        finally:
            # Retain partial evidence even when the shell command times out.
            with path.open('a', encoding='utf-8') as stream:
                stream.write(normalized(bytes(guest.transcript[transcript_start:])))
        require(f'PLASMA_FAILURE_CLIENT_END:{client_pid}:{index}' in marker_text(output).splitlines(),
                'client diagnostic command did not complete')
        capture['samples'].append({'started_monotonic': started, 'completed_monotonic': time.monotonic(),
                                   'tasks': failure_task_stats(output, client_pid)})
        if index == 0:
            pump(guest, 0.5)
    first, second = (sample['tasks'] for sample in capture['samples'])
    capture['appeared_tids'] = sorted(set(second) - set(first), key=int)
    capture['disappeared_tids'] = sorted(set(first) - set(second), key=int)
    for tid in sorted(set(first) & set(second), key=int):
        before, after = first[tid], second[tid]
        if (before['start_ticks'] == after['start_ticks']
                and before['user_ticks'] <= after['user_ticks']
                and before['system_ticks'] <= after['system_ticks']):
            capture['cpu_deltas'][tid] = {'user_ticks': after['user_ticks'] - before['user_ticks'],
                                          'system_ticks': after['system_ticks'] - before['system_ticks'],
                                          'accounting': after['accounting']}
        else:
            capture['cpu_deltas'][tid] = {'unavailable_reason': 'task identity or counters changed'}
    capture.update(path=str(path), sha256=sha256(path))
    return capture


def failure_diagnostics(guest: PlasmaGuest, qmp: QMP | None, wrapper: int,
                        log_path: Path, screenshot: Path, client_pid: int = 0) -> dict:
    """Capture the failed real session before signalling any session process."""
    result: dict = {}
    errors = []
    # A failed capture must never leave an earlier run's same-named artifact
    # looking like evidence from this kernel/archive pair.
    for suffix in ('-diagnostics.txt', '-client.txt', '-maps.txt', '-registers.json'):
        try:
            log_path.with_name(log_path.stem + suffix).unlink(missing_ok=True)
        except OSError as error:
            errors.append('old diagnostic artifact: ' + str(error))
    if qmp is not None and guest.process.poll() is None:
        path = screenshot.with_name(screenshot.stem + '-failed.ppm')
        try:
            path.parent.mkdir(parents=True, exist_ok=True)
            path.unlink(missing_ok=True)
            qmp.execute('screendump', {'filename': str(path.resolve())})
            width, height, _ = pixels(path)
            result['scanout'] = {'path': str(path), 'sha256': sha256(path),
                                 'width': width, 'height': height}
        except (TestFailure, OSError, ValueError) as error:
            errors.append('scanout: ' + str(error))
        try:
            result['register_sampling'] = failure_register_samples(guest, qmp, log_path)
        except (TestFailure, OSError, ValueError) as error:
            errors.append('register sampling: ' + str(error))
    if wrapper and guest.process.poll() is None:
        try:
            if guest.command_pending:
                # An immediate kernel-event exception may have interrupted a
                # foreground dbus-send. Consume its actual prompt before
                # issuing diagnostic shell commands, avoiding queued-line races.
                guest.expect(timeout=min(20.0, guest.timeout))
                guest.command_pending = False
            if client_pid > 1:
                try:
                    result['client_tasks'] = failure_client_tasks(guest, client_pid, log_path)
                except (TestFailure, OSError, ValueError) as error:
                    errors.append('client tasks: ' + str(error))
                    partial = log_path.with_name(log_path.stem + '-client.txt')
                    if partial.is_file():
                        result['client_tasks'] = {
                            'pid': client_pid, 'path': str(partial), 'sha256': sha256(partial),
                            'capture_error': str(error), 'complete': False}
                    if guest.command_pending:
                        guest.expect(timeout=min(10.0, guest.timeout))
                        guest.command_pending = False
            state = f'/tmp/kamome-kde-{wrapper}'
            command = ('echo PLASMA_FAILURE_DIAGNOSTICS_BEGIN; '
                       f'for file in {SESSION_LOG} {state}/compositor.log {state}/kwin.log {state}/dbus.log; do '
                       'echo PLASMA_FAILURE_LOG:$file; if test -f "$file"; then cat "$file"; fi; done; '
                       'cat /proc/meminfo; '
                       f'for role in wrapper compositor kwin client dbus; do '
                       f'if test -s {state}/$role.pid; then p=$(cat {state}/$role.pid); '
                       'echo PLASMA_FAILURE_ROLE:$role:$p; cat /proc/$p/status; cat /proc/$p/stat; fi; done; '
                       'echo PLASMA_FAILURE_DIAGNOSTICS_END')
            require(len(command.encode('ascii')) <= 1023, 'failure diagnostic command exceeds ASH limit')
            output = guest.command(command, timeout=min(30.0, guest.timeout))
            require('PLASMA_FAILURE_DIAGNOSTICS_END' in marker_text(output).splitlines(),
                    'failure diagnostic command did not complete')
            path = log_path.with_name(log_path.stem + '-diagnostics.txt')
            path.write_text(output, encoding='utf-8')
            result['session_logs_and_processes'] = {'path': str(path), 'sha256': sha256(path)}
            if client_pid > 1:
                path = log_path.with_name(log_path.stem + '-maps.txt')
                command = (f'echo PLASMA_FAILURE_MAPS_BEGIN:{client_pid}; '
                           f'ls -ld /proc/{client_pid}/exe; cat /proc/{client_pid}/maps; '
                           f'echo PLASMA_FAILURE_MAPS_END:{client_pid}')
                transcript_start = len(guest.transcript)
                try:
                    output = guest.command(command, timeout=min(30.0, guest.timeout))
                    require(f'PLASMA_FAILURE_MAPS_END:{client_pid}' in marker_text(output).splitlines(),
                            'client maps command did not complete')
                    result['client_mappings'] = {'pid': client_pid, 'complete': True}
                except (TestFailure, OSError, ValueError) as error:
                    errors.append('client maps: ' + str(error))
                    result['client_mappings'] = {'pid': client_pid, 'complete': False,
                                                 'capture_error': str(error)}
                finally:
                    path.write_text(normalized(bytes(guest.transcript[transcript_start:])), encoding='utf-8')
                    result['client_mappings'].update(path=str(path), sha256=sha256(path))
        except (TestFailure, OSError, ValueError) as error:
            errors.append('session logs: ' + str(error))
    if errors:
        result['capture_errors'] = errors
    return result


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('kernel', nargs='?', type=Path, default=ROOT / 'build/kernel.elf')
    parser.add_argument('--archive', type=Path, default=ROOT / 'build/desktop/runtime.kar')
    parser.add_argument('--qemu', default=os.environ.get('QEMU', 'qemu-system-aarch64'))
    parser.add_argument('--timeout', type=float, default=180)
    parser.add_argument('--log', type=Path, default=ROOT / 'build/plasma-uart.log')
    parser.add_argument('--report', type=Path, default=ROOT / 'build/plasma-release-report.json')
    parser.add_argument('--screenshot', type=Path, default=ROOT / 'build/plasma-screen.ppm')
    args = parser.parse_args()
    report: dict = {'schema': 1, 'result': 'failed', 'session_passed': False, 'phases': {},
                    'execution_environment': 'Kamome AArch64 EL0 under system QEMU',
                    'expected_plasma_version': PLASMA_VERSION, 'expected_kwin_version': KWIN_VERSION}
    guest: PlasmaGuest | None = None
    qmp: QMP | None = None
    wrapper = 0
    stopped = False
    phase = 'inputs'
    result = 1
    with tempfile.TemporaryDirectory(prefix='kamome-plasma-') as temporary:
        try:
            require(args.timeout > 0, 'timeout must be positive')
            require(args.kernel.is_file() and args.archive.is_file(), 'kernel or desktop archive is missing')
            require(',' not in str(args.archive.resolve()), 'QEMU archive path cannot contain a comma')
            qemu_path = shutil.which(args.qemu)
            require(qemu_path is not None, 'QEMU executable is missing')
            report.update(kernel_sha256=sha256(args.kernel), archive_sha256=sha256(args.archive),
                          qemu_executable=str(Path(qemu_path).resolve()))
            control = Path(temporary) / 'qmp'
            QMP.create_pipe(control)
            args.log.parent.mkdir(parents=True, exist_ok=True)
            args.log.write_text('', encoding='utf-8')
            guest = PlasmaGuest([
                qemu_path, '-machine', 'virt,secure=off,virtualization=off,gic-version=2',
                '-cpu', 'cortex-a53', '-m', '3072M', '-smp', '1', '-display', 'none',
                '-monitor', 'none', '-serial', 'stdio', '-nic', 'none', '-qmp', f'pipe:{control}',
                '-global', 'virtio-mmio.force-legacy=false', '-device', 'virtio-rng-device',
                '-device', 'virtio-gpu-device', '-device', 'virtio-keyboard-device', '-device', 'virtio-mouse-device',
                '-append', 'kamome.desktop=1', '-kernel', str(args.kernel.resolve()),
                '-device', f'loader,file={args.archive.resolve()},addr=0xc0000000,force-raw=on',
            ], b'/ # ', args.timeout)
            guest.live_log = args.log
            qmp = QMP(control, guest, args.timeout)
            phase = 'normal-init'
            boot = guest.expect()
            require('Kamome 0.5' in boot and 'SELFTEST PASS' in boot and 'Kamome init: PID 1' in boot,
                    'desktop profile did not boot the real kernel, init and normal shell')
            check_init(guest)
            report['phases'][phase] = 'passed'
            process_baseline = process_snapshot(guest, 'before')
            report['process_inventory'] = {'baseline': sorted(process_baseline)}
            phase = 'session-processes'
            output = checked(guest, f'/bin/sh /share/kamome/start-kde.sh --plasma > {SESSION_LOG} 2>&1 & '
                             'plasma_wrapper_pid=$!; printf "PLASMA_WRAPPER_PID:%s\\n" "$plasma_wrapper_pid"; '
                             'kill -0 "$plasma_wrapper_pid"', 'start genuine Plasma session')
            ids = re.findall(r'^PLASMA_WRAPPER_PID:(\d+)\s*$', output, re.M)
            require(len(ids) == 1 and int(ids[0]) > 1, 'missing real wrapper child PID')
            wrapper = int(ids[0])
            state_dir = f'/tmp/kamome-kde-{wrapper}'
            pids = wait_for_session(guest, wrapper, state_dir)
            report['processes'] = pids
            report['phases'][phase] = 'passed'
            phase = 'upstream-dbus-state'
            support = checked(guest, dbus('org.kde.KWin', '/KWin', 'org.kde.KWin.supportInformation'),
                              'query running upstream KWin')
            require(re.search(r'KWin version: ' + re.escape(KWIN_VERSION) + r'(?:\\n|\n)', support) is not None,
                    'running KWin did not report its pinned upstream version')
            require('Operation Mode: Wayland' in support, 'KWin is not operating as a Wayland compositor')
            report['kwin_support_information'] = support
            report['plasma_readiness'] = {}
            state, panel, widget = wait_for_desktop(guest, pids, report['plasma_readiness'])
            report['plasma_state'] = state
            report['phases'][phase] = 'passed'
            phase = 'real-panel-geometry'
            # Plasma reports its panel model before the first scanout. Wait
            # for the rendered session before asking KWin to select the dock.
            capture_stable(guest, qmp, Path(temporary) / 'initial-desktop.ppm',
                           (128, 96, 896, 672), require_drawn_desktop=True)
            pointer = Pointer(guest, qmp)
            frame = inspect_panel(guest, qmp, pointer, state_dir, state, panel, widget)
            report['panel_window'] = frame
            region = desktop_region(frame, panel['location'])
            report['comparison_region'] = list(region)
            report['phases'][phase] = 'passed'
            phase = 'drawn-desktop'
            pointer.move(1000, 24)
            baseline = capture_stable(guest, qmp, args.screenshot, region, require_drawn_desktop=True)
            report['desktop_render'] = desktop_render_state(baseline, 1024, region)
            require(report['desktop_render']['ready'], 'real Plasma desktop region is not drawn')
            report['desktop_colors'] = report['desktop_render']['colors']
            report['phases'][phase] = 'passed'
            phase = 'launcher-mouse-input'
            menu_path = args.screenshot.with_name(args.screenshot.stem + '-menu.ppm')
            closed_path = args.screenshot.with_name(args.screenshot.stem + '-closed.ppm')
            area = (region[2] - region[0]) * (region[3] - region[1])
            minimum = max(10000, area // 50)
            # A real popup leaves desktop background visible. Reject a global
            # wallpaper/scene replacement before sending the closing key.
            maximum = area * 98 // 100
            pointer.move(*frame['launcher_point'])
            click(qmp, guest)
            pointer.move(1000, 24)
            opened = capture_stable(guest, qmp, menu_path, region, baseline,
                                    minimum_change=minimum, maximum_change=maximum)
            qmp.key('esc', True)
            qmp.key('esc', False)
            closed = capture_stable(guest, qmp, closed_path, region, baseline, maximum_change=max(512, area // 500))
            opened_change = changed_pixels(baseline, opened, 1024, region)
            closed_change = changed_pixels(baseline, closed, 1024, region)
            require(changed_pixels(opened, closed, 1024, region) >= minimum,
                    'Escape did not remove the drawn launcher popup')
            require(owner_pid(guest, 'org.kde.plasmashell')[0] == pids['client']
                    and owner_pid(guest, 'org.kde.KWin')[0] == pids['kwin'],
                    'real desktop processes did not survive the input test')
            report['launcher'] = {'panel_id': panel['id'], 'applet_id': widget['id'], 'applet_type': widget['type'],
                                  'open_changed_pixels': opened_change, 'closed_changed_pixels': closed_change,
                                  'required_open_pixels': minimum, 'maximum_open_pixels': maximum}
            report['screenshots'] = {name: {'path': str(path), 'sha256': sha256(path)} for name, path in
                                     (('desktop', args.screenshot), ('launcher', menu_path), ('closed', closed_path))}
            report['phases'][phase] = 'passed'
            print('PASS genuine Plasma desktops/panels/applets and KWin own the real session bus', flush=True)
            print('PASS real mouse opens the drawn upstream launcher; Escape restores the desktop', flush=True)
            phase = 'session-cleanup'
            stop_output = stop_session(guest, wrapper, state_dir, pids)
            stopped = True
            report.update(desktop_services_cleanup_evidence(stop_output, pids))
            wait_for_process_baseline(guest, process_baseline, report['process_inventory'])
            check_init(guest)
            report['phases'][phase] = 'passed'
            phase = 'pid1-poweroff'
            guest.send(b'initctl poweroff\n')
            require(guest.wait_exit() == 0, 'normal PID 1 did not power off QEMU with status zero')
            report['phases'][phase] = 'passed'
            result = 0
        except (TestFailure, OSError, ValueError, KeyError, TypeError) as error:
            report['failed_phase'] = phase
            report['error'] = str(error)
            print(f'FAIL [{phase}]: {error}', file=sys.stderr, flush=True)
        finally:
            if guest is not None:
                # Disable only the immediate exception so failure evidence can
                # be read. The original failure is preserved and the complete
                # final UART is still checked after all diagnostics and teardown.
                guest.watch_kernel_events = False
                if result:
                    report['failure_diagnostics'] = failure_diagnostics(
                        guest, qmp, wrapper, args.log, args.screenshot,
                        report.get('processes', {}).get('client', 0))
                if result and wrapper and not stopped and guest.process.poll() is None:
                    # Only the wrapper launched by this harness is signalled.
                    # Preserve its logs even when startup has failed. QEMU's
                    # final close remains bounded if guest teardown is broken.
                    if guest.command_pending:
                        report['cleanup_error'] = ('shell cleanup was not queued: a diagnostic or foreground '
                                                   'command has not returned its prompt; QEMU close remains bounded')
                    else:
                        try:
                            shell(guest, f'kill -TERM {wrapper} 2>/dev/null; wait {wrapper}; '
                                  f'cat {SESSION_LOG}', timeout=min(args.timeout, 20))
                        except (TestFailure, OSError) as cleanup_error:
                            report['cleanup_error'] = str(cleanup_error)
                if qmp is not None:
                    qmp.close()
                guest.close()
                uart = normalized(bytes(guest.transcript))
                args.log.parent.mkdir(parents=True, exist_ok=True)
                args.log.write_text(uart, encoding='utf-8')
                events = unexpected_kernel_events(uart)
                report['unexpected_kernel_events'] = events
                desktop_errors = plasma_desktop_errors(uart)
                report['unexpected_desktop_errors'] = desktop_errors
                report['uart_log'] = str(args.log)
                if events:
                    result = 1
                    report.setdefault('failed_phase', 'complete-final-uart')
                    report.setdefault('error', 'unexpected kernel events in the complete final UART')
                    print('FAIL: complete final UART contains ' + repr(events), file=sys.stderr)
                if desktop_errors:
                    result = 1
                    report.setdefault('failed_phase', 'complete-final-uart')
                    report.setdefault('error', 'desktop KIO worker errors in the complete final UART')
                    print('FAIL: complete final UART contains desktop errors ' + repr(desktop_errors), file=sys.stderr)
                if result == 0:
                    report['phases']['complete-final-uart'] = 'passed'
            report['result'] = 'passed' if result == 0 else 'failed'
            report['session_passed'] = result == 0
            args.report.parent.mkdir(parents=True, exist_ok=True)
            args.report.write_text(json.dumps(report, indent=2, ensure_ascii=False) + '\n', encoding='utf-8')
    if result == 0:
        print('ALL PLASMA SESSION ACCEPTANCE TESTS PASSED', flush=True)
    return result


if __name__ == '__main__':
    raise SystemExit(main())
