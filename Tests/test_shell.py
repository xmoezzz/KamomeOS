#!/usr/bin/env python3
"""Exercise unmodified BusyBox ash and real musl inside Kamome QEMU.

No shell parser or syscall emulator runs in this Python process. Commands travel
over QEMU's serial UART to /bin/sh, whose actual foreground jobs run at EL0.
"""
from __future__ import annotations
import argparse
import os
from pathlib import Path
import re
import shlex
import shutil
import sys
import time

from test_qemu import SerialGuest, TestFailure, normalized, require


def mark(text: str) -> None:
    print('PASS '+text,flush=True)


def contains(output: str, text: str) -> None:
    # Editing may add ANSI cursor sequences to the echoed input line. Require
    # the result as its own output line to avoid passing on the input echo.
    lines=output.replace('\x1b[K','').splitlines()
    require(text in lines,f'missing result line {text!r}; UART response: {output!r}')


def run_suite(guest: SerialGuest, *, repeat: int) -> None:
    boot=guest.expect()
    require('Kamome 0.5' in boot,'missing Kamome 0.5 boot banner')
    require('MMU:' in boot,'MMU boot report is absent')
    help_text=guest.command('busybox --help')
    require('BusyBox v1.38.0' in help_text,'upstream BusyBox multicall executable did not run')
    require('ash' in help_text and 'cat' in help_text and 'grep' in help_text,
            'expected upstream applets missing from BusyBox help')
    contains(guest.command('echo SHELL_UPSTREAM_OK'),'SHELL_UPSTREAM_OK')
    mark('normal boot enters upstream BusyBox ash at EL0')

    output=guest.command('/bin/libc-test')
    for line in ('PASS musl auxv, initialized TLS, allocator, errno, formatted stdio',
                 'PASS musl FILE streams and directory streams',
                 'PASS musl fork TLS isolation, sigaction, mask, pending delivery',
                 'PASS musl controlling tty detach and background TCSETS stop/resume',
                 'LIBC TESTS PASSED'):
        contains(output,line)
    require('LIBC FAIL' not in output,'real musl regression failed')
    mark('upstream musl TLS, malloc, stdio, DIR streams, fork and signals')

    # Cursor-left + erase must edit the middle of a line in ash's editor.
    guest.send(b'echo EDIT_XK\x1b[D\x7fO\n')
    edited=guest.expect(b'\nEDIT_OK')+guest.expect()
    contains(edited,'EDIT_OK')
    guest.send(b'\x1b[A\n')
    recalled=guest.expect(b'\nEDIT_OK')+guest.expect()
    contains(recalled,'EDIT_OK')
    guest.send(b'echo PARTIAL_MUST_NOT_RUN')
    time.sleep(0.05)
    guest.send(b'\x03')
    interrupted=guest.expect()
    require('PARTIAL_MUST_NOT_RUN' not in interrupted.splitlines(),
            'Ctrl-C executed a partially entered command')
    contains(guest.command('echo EDITOR_CTRL_C_OK'),'EDITOR_CTRL_C_OK')
    mark('upstream line editor cursor motion, history and interrupted partial input')

    contains(guest.command("x='alpha beta'; printf '<%s>\\n' \"$x\""),'<alpha beta>')
    contains(guest.command("greet() { printf 'HELLO:%s\\n' \"$1\"; }; greet world"),'HELLO:world')
    contains(guest.command('n=0; for x in 1 2 3 4; do n=$((n+x)); done; [ "$n" -eq 10 ] && echo LOOP_OK'),'LOOP_OK')
    contains(guest.command("case hello in h*) echo CASE_OK;; *) false;; esac"),'CASE_OK')
    contains(guest.command("x=outer; (x=inner); [ \"$x\" = outer ] && echo SUBSHELL_OK"),'SUBSHELL_OK')
    contains(guest.command("sh -c 'exit 7'; r=$?; [ \"$r\" -eq 7 ] && echo EXIT_STATUS_OK"),'EXIT_STATUS_OK')
    contains(guest.command("export PROBE=from_parent; sh -c 'printf \"ENV:%s\\n\" \"$PROBE\"'"),'ENV:from_parent')
    mark('quotes, functions, loops, case, arithmetic, subshell isolation, exec status and environment')

    contains(guest.command("printf 'pear\\napple\\npear\\n' | sort | head -n 1"),'apple')
    output=guest.command("printf 'one\\ntwo\\n' >/tmp/shell-data; printf 'three\\n' >>/tmp/shell-data; cat /tmp/shell-data")
    for line in ('one','two','three'):contains(output,line)
    contains(guest.command("v=$(cat /tmp/shell-data | tail -n 1); [ \"$v\" = three ] && echo SUBSTITUTION_OK"),'SUBSTITUTION_OK')
    contains(guest.command("cat /tmp/shell-data | grep '^t' | sed 's/t/T/'"),'Two')
    output=guest.command('touch /tmp/glob-a /tmp/glob-b; printf "%s\\n" /tmp/glob-*')
    contains(output,'/tmp/glob-a');contains(output,'/tmp/glob-b')
    contains(guest.command("{ cat <<'END_KAMOME'\nliteral $HOME\nEND_KAMOME\n} >/tmp/here; [ \"$(cat /tmp/here)\" = 'literal $HOME' ] && echo HEREDOC_OK"),'HEREDOC_OK')
    contains(guest.command('cp /tmp/shell-data /tmp/copied; mv /tmp/copied /tmp/moved; [ -f /tmp/moved ] && echo FILE_APPLETS_OK'),'FILE_APPLETS_OK')
    contains(guest.command('mkdir /tmp/dir; cd /tmp/dir; pwd'),'/tmp/dir')
    guest.command('cd /; rmdir /tmp/dir; rm /tmp/shell-data /tmp/glob-a /tmp/glob-b /tmp/here /tmp/moved')
    mark('external applets, pipelines, redirections, substitution, globbing and quoted here-documents')

    contains(guest.command("printf '#!/bin/sh\\nprintf \"SCRIPT:%%s:%%s\\\\n\" \"$1\" \"$#\"\\n' >/tmp/real-script; chmod 0755 /tmp/real-script; /tmp/real-script 'hello world'"),'SCRIPT:hello world:1')
    output=guest.command("printf '#!/bin/false\\necho WRONG_INTERPRETER\\n' >/tmp/false-script; chmod 0755 /tmp/false-script; /tmp/false-script; r=$?; [ \"$r\" -eq 1 ] && echo SHEBANG_SELECTION_OK")
    contains(output,'SHEBANG_SELECTION_OK')
    require('WRONG_INTERPRETER' not in output.splitlines(),'kernel ignored requested shebang interpreter')
    output=guest.command("printf '#!/bin/sh -e\\nfalse\\necho ERR_CONTINUED\\n' >/tmp/errexit-script; chmod 0755 /tmp/errexit-script; /tmp/errexit-script; r=$?; [ \"$r\" -eq 1 ] && echo SHEBANG_OPTION_OK")
    contains(output,'SHEBANG_OPTION_OK')
    require('ERR_CONTINUED' not in output.splitlines(),'kernel dropped the shebang optional argument')
    guest.command('rm /tmp/real-script /tmp/false-script /tmp/errexit-script')
    mark('kernel shebang interpreter selection, optional argument and script argv')

    contains(guest.command("printf 'value\\n' | { IFS= read -r value; [ \"$value\" = value ] && echo READ_OK; }"),'READ_OK')

    contains(guest.command("trap 'echo TRAP_USR1_OK' USR1; kill -USR1 $$; trap - USR1"),'TRAP_USR1_OK')
    contains(guest.command('sleep 1 & p=$!; wait "$p" && echo BACKGROUND_WAIT_OK'),'BACKGROUND_WAIT_OK')
    mark('shell traps and background child wait')

    # Stop a real foreground job via UART Ctrl-Z, resume in the background,
    # return it to the foreground and interrupt it via UART Ctrl-C.
    guest.send(b'sleep 60\n')
    time.sleep(0.15)
    guest.send(b'\x1a')
    stopped=guest.expect()
    require('Stopped' in stopped or 'stopped' in stopped,f'Ctrl-Z did not stop foreground job: {stopped!r}')
    jobs=guest.command('jobs')
    require('Stopped' in jobs or 'stopped' in jobs,'jobs did not retain stopped child')
    guest.command('bg')
    jobs=guest.command('jobs')
    require('Running' in jobs or 'running' in jobs,'bg did not resume stopped child')
    guest.send(b'fg\n')
    time.sleep(0.15)
    guest.send(b'\x03')
    guest.expect()
    contains(guest.command('r=$?; printf "INT_STATUS:%s\\n" "$r"'),'INT_STATUS:130')
    contains(guest.command('echo SHELL_SURVIVED_CTRL_C'),'SHELL_SURVIVED_CTRL_C')
    mark('foreground process groups, Ctrl-Z, jobs, bg, fg and Ctrl-C')

    for index in range(repeat):
        command='i=0; while [ "$i" -lt 12 ]; do sh -c "true" || break; i=$((i+1)); done; [ "$i" -eq 12 ] && echo REUSE_OK'
        contains(guest.command(command),'REUSE_OK')
        mark(f'upstream shell fork/vfork/exec/wait slot reuse ({index+1}/{repeat})')

    guest.send(b'poweroff -f\n')
    require(guest.wait_exit()==0,'BusyBox poweroff did not reach PSCI shutdown')
    mark('upstream poweroff applet invokes kernel reboot syscall')


def main() -> int:
    parser=argparse.ArgumentParser(description=__doc__)
    root=Path(__file__).resolve().parent.parent
    parser.add_argument('elf',nargs='?',type=Path,default=root/'build/kernel.elf')
    parser.add_argument('--qemu',default=os.environ.get('QEMU','qemu-system-aarch64'))
    parser.add_argument('--prompt',default='/ # ')
    parser.add_argument('--timeout',type=float,default=40.0)
    parser.add_argument('--stress',action='store_true')
    parser.add_argument('--log',type=Path)
    args=parser.parse_args()
    require(args.elf.is_file(),f'ELF does not exist: {args.elf}')
    qemu=shutil.which(args.qemu)
    require(qemu is not None,f'QEMU not found: {args.qemu}')
    command=[qemu,'-machine','virt,secure=off,virtualization=off,gic-version=2',
             '-cpu','cortex-a53','-m','2048M','-smp','1','-display','none',
             '-monitor','none','-serial','stdio','-nic','none','-global','virtio-mmio.force-legacy=false','-device','virtio-rng-device','-kernel',str(args.elf.resolve())]
    print('QEMU:',shlex.join(command),flush=True)
    guest=SerialGuest(command,args.prompt.encode(),args.timeout)
    try:
        run_suite(guest,repeat=4 if args.stress else 1)
        print('ALL UPSTREAM SHELL TESTS PASSED',flush=True)
        return 0
    except (TestFailure,OSError) as error:
        print(f'FAIL {error}',file=sys.stderr,flush=True)
        print(normalized(bytes(guest.transcript[-10000:])),file=sys.stderr)
        return 1
    finally:
        guest.close()
        if args.log:
            args.log.parent.mkdir(parents=True,exist_ok=True)
            args.log.write_text(normalized(bytes(guest.transcript)))
            print(f'UART transcript: {args.log}',flush=True)


if __name__=='__main__':
    try:raise SystemExit(main())
    except (TestFailure,OSError) as error:
        print(f'FAIL {error}',file=sys.stderr)
        raise SystemExit(1)
