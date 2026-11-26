#!/usr/bin/env python3
"""Run the unmodified upstream Rust Yash shell in the full Kamome guest.

The host only exchanges serial bytes. Parsing, expansion, fork/exec, pipes,
job control, Rust std, and musl all execute in the AArch64 EL0 guest.
"""
from __future__ import annotations

import argparse
import os
from pathlib import Path
import shlex
import shutil
import sys
import time

from test_qemu import SerialGuest, TestFailure, normalized, require


def contains(output: str, expected: str) -> None:
    lines = output.replace('\x1b[K', '').splitlines()
    require(expected in lines, f'missing result line {expected!r}; UART: {output!r}')


def mark(text: str) -> None:
    print('PASS ' + text, flush=True)


def run_suite(guest: SerialGuest) -> None:
    boot = guest.expect()
    require('Kamome 0.5' in boot, 'missing Kamome 0.5 boot banner')
    contains(guest.command('/bin/yash3 --version'), 'yash 3.7.0')
    contains(guest.command('/bin/yash --version'), 'yash 3.7.0')
    mark('upstream Yash 3.7.0 static Rust/musl executable and hard-link alias')

    def script(source: str, expected: str) -> None:
        contains(guest.command('/bin/yash3 -c ' + shlex.quote(source)), expected)

    script("x='alpha beta'; f() { printf 'RUST_QUOTE:%s\\n' \"$1\"; }; f \"$x\"",
           'RUST_QUOTE:alpha beta')
    script('n=0; for i in 1 2 3 4; do n=$((n+i)); done; '
           '[ "$n" -eq 10 ] && echo RUST_LOOP_OK', 'RUST_LOOP_OK')
    script('case hello in h*) echo RUST_CASE_OK;; *) false;; esac', 'RUST_CASE_OK')
    script('x=outer; (x=inner); [ "$x" = outer ] && echo RUST_SUBSHELL_OK',
           'RUST_SUBSHELL_OK')
    script('sh -c "exit 7"; s=$?; [ "$s" -eq 7 ] && echo RUST_STATUS_OK',
           'RUST_STATUS_OK')
    mark('Rust shell quotes, functions, control flow, arithmetic and process status')

    script("v=$(printf 'pear\\napple\\npear\\n' | sort | head -n 1); "
           '[ "$v" = apple ] && echo RUST_PIPE_OK', 'RUST_PIPE_OK')
    script("printf 'one\\n' >/tmp/yash-data; printf 'two\\n' >>/tmp/yash-data; "
           '[ "$(tail -n 1 /tmp/yash-data)" = two ] && echo RUST_REDIRECT_OK',
           'RUST_REDIRECT_OK')
    script('touch /tmp/yash-a /tmp/yash-b; set -- /tmp/yash-[ab]; '
           '[ "$#" -eq 2 ] && echo RUST_GLOB_OK', 'RUST_GLOB_OK')
    script("cat <<'YASH_END' >/tmp/yash-heredoc\nliteral $HOME\nYASH_END\n"
           '[ "$(cat /tmp/yash-heredoc)" = \'literal $HOME\' ] && echo RUST_HEREDOC_OK',
           'RUST_HEREDOC_OK')
    script('cd /tmp; [ "$PWD" = /tmp ] && echo RUST_CD_OK', 'RUST_CD_OK')
    mark('real fork/exec, external BusyBox pipelines, substitution, files and globbing')

    script("trap 'echo RUST_TRAP_OK' USR1; kill -USR1 $$", 'RUST_TRAP_OK')
    script('sleep 1 & p=$!; wait "$p" && echo RUST_WAIT_OK', 'RUST_WAIT_OK')
    script('i=0; while [ "$i" -lt 8 ]; do sh -c true || break; '
           'i=$((i+1)); done; [ "$i" -eq 8 ] && echo RUST_REUSE_OK',
           'RUST_REUSE_OK')
    mark('Rust shell signal traps, background waiting and repeated child reaping')

    # Upstream Yash deliberately initializes PS1 instead of trusting an
    # inherited prompt. Set it inside the interactive shell after first input.
    parent_prompt = guest.prompt
    guest.send(b'/bin/yash3 --norcfile -i\n')
    guest.expect(b'\n$ ')
    guest.send(b"PS1='YASH_READY> '; PS2='YASH_MORE> '\n")
    guest.expect(b'\nYASH_READY> ')
    guest.prompt = b'YASH_READY> '
    contains(guest.command('echo RUST_INTERACTIVE_OK'), 'RUST_INTERACTIVE_OK')
    guest.send(b'sleep 60\n')
    time.sleep(0.15)
    guest.send(b'\x1a')
    stopped = guest.expect()
    require('stop' in stopped.lower(), f'Rust shell did not report stopped job: {stopped!r}')
    require('stop' in guest.command('jobs').lower(), 'Rust jobs lost stopped child')
    guest.command('bg')
    guest.send(b'fg\n')
    time.sleep(0.15)
    guest.send(b'\x03')
    guest.expect()
    contains(guest.command('echo RUST_CTRL_C_OK'), 'RUST_CTRL_C_OK')
    guest.send(b'exit\n')
    guest.prompt = parent_prompt
    guest.expect()
    contains(guest.command('echo ASH_RETURN_OK'), 'ASH_RETURN_OK')
    mark('upstream interactive Yash prompt, Ctrl-Z/jobs/bg/fg/Ctrl-C, return to ash')

    guest.command('rm /tmp/yash-data /tmp/yash-a /tmp/yash-b /tmp/yash-heredoc')
    guest.send(b'poweroff -f\n')
    require(guest.wait_exit() == 0, 'poweroff failed')
    mark('guest shutdown after Rust shell execution')


def main() -> int:
    root = Path(__file__).resolve().parent.parent
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('elf', nargs='?', type=Path, default=root / 'build/kernel.elf')
    parser.add_argument('--qemu', default=os.environ.get('QEMU', 'qemu-system-aarch64'))
    parser.add_argument('--prompt', default='/ # ')
    parser.add_argument('--timeout', type=float, default=40.0)
    parser.add_argument('--log', type=Path, default=root / 'build/rust-shell-uart.log')
    args = parser.parse_args()
    require(args.elf.is_file(), f'ELF missing: {args.elf}')
    qemu = shutil.which(args.qemu)
    require(qemu is not None, f'QEMU not found: {args.qemu}')
    command = [qemu, '-machine', 'virt,secure=off,virtualization=off,gic-version=2',
               '-cpu', 'cortex-a53', '-m', '2048M', '-smp', '1', '-display', 'none',
               '-monitor', 'none', '-serial', 'stdio', '-nic', 'none',
               '-global', 'virtio-mmio.force-legacy=false', '-device', 'virtio-rng-device',
               '-kernel', str(args.elf.resolve())]
    print('QEMU:', shlex.join(command), flush=True)
    guest = SerialGuest(command, args.prompt.encode(), args.timeout)
    try:
        run_suite(guest)
        print('ALL RUST SHELL TESTS PASSED', flush=True)
        return 0
    except (TestFailure, OSError) as error:
        print(f'FAIL {error}', file=sys.stderr, flush=True)
        print(normalized(bytes(guest.transcript[-10000:])), file=sys.stderr)
        return 1
    finally:
        guest.close()
        args.log.parent.mkdir(parents=True, exist_ok=True)
        args.log.write_text(normalized(bytes(guest.transcript)))


if __name__ == '__main__':
    raise SystemExit(main())
