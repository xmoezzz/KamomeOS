#!/usr/bin/env python3
"""Boot real PID 1, exercise its service protocol and prove orphan reaping."""
from __future__ import annotations
import argparse
import os
from pathlib import Path
import re
import shutil
import sys
import time
from test_qemu import SerialGuest, TestFailure, normalized, require
from test_shell import contains


def service(output: str, name: str) -> tuple[str, int, int]:
    found = re.search(r'^'+re.escape(name)+r' (\w+) pid=(\d+) starts=(\d+) status=\d+$', output, re.M)
    require(found is not None, f'No status for {name}: {output!r}')
    return found.group(1), int(found.group(2)), int(found.group(3))


def await_service(guest: SerialGuest, name: str, state: str, minimum_starts: int = 0) -> tuple[str, int, int]:
    deadline=time.monotonic()+15
    while time.monotonic()<deadline:
        result=service(guest.command('initctl status'),name)
        if result[0]==state and result[2]>=minimum_starts:return result
        time.sleep(0.05)
    raise TestFailure(f'{name} never reached {state}, starts>={minimum_starts}: {result}')


def run_suite(guest: SerialGuest) -> None:
    boot=guest.expect()
    require('Kamome 0.5' in boot and 'Kamome init: PID 1' in boot, 'normal boot did not start real init')
    initial=guest.command('initctl status')
    require(re.search(r'^INIT pid=1 reaped=\d+ adopted=\d+ state=running$',initial,re.M) is not None,'initctl did not reach PID 1 socket')
    require(service(initial,'startup')[0]=='done','oneshot startup dependency did not finish')
    console=service(initial,'console')
    require(console[0]=='running' and console[1]>1,'console not a child of init')
    print('PASS PID 1 control socket, oneshot dependency and console session',flush=True)
    output=guest.command('init-test')
    for line in ('PASS init PID 1 adopts and reaps orphan process',
                 'PASS getrandom uses virtio entropy and validates flags',
                 'PASS pselect readiness, atomic signal mask and restoration', 'INIT TESTS PASSED'):
        contains(output,line)
    timers=guest.command('timer-test')
    contains(timers,'TIMER TESTS PASSED')
    require('TIMER TEST FAIL' not in timers,'timerfd regression failed')
    print('PASS timerfd relative/absolute/periodic timers, epoll and shared FD lifetime',flush=True)
    status=guest.command('initctl status')
    match=re.search(r'adopted=(\d+)',status)
    require(match is not None and int(match.group(1))>0,'PID 1 did not account for adopted child')
    print('PASS orphan adoption/reaping, hardware entropy and pselect signal semantics',flush=True)

    guest.command("printf 'probe_once once startup /bin/init-test --once\\nprobe respawn probe_once /bin/init-test --service\\n' >>/etc/init.conf; initctl reload")
    probe=await_service(guest,'probe','running',1)
    require(service(guest.command('initctl status'),'probe_once')[0]=='done','dependent service started before successful once service')
    contains(guest.command('cat /run/oneshot-done'),'done')
    guest.command(f'kill -KILL {probe[1]}')
    replacement=await_service(guest,'probe','running',2)
    require(replacement[1]!=probe[1],'respawn reused the dead child instead of fork/exec')
    guest.command('initctl stop probe');await_service(guest,'probe','stopped',2)
    guest.command('initctl start probe');await_service(guest,'probe','running',3)
    print('PASS dependency ordering, crash restart, explicit stop and start',flush=True)

    guest.command("printf 'slow_once once startup /bin/sleep 60\\nfamily respawn startup /bin/init-test --family\\n' >>/etc/init.conf; initctl reload")
    once=await_service(guest,'slow_once','running',1)
    guest.command('initctl restart slow_once')
    once_restarted=await_service(guest,'slow_once','running',2)
    require(once_restarted[1]!=once[1],'explicit once restart lost its intent while reaping')
    guest.command('initctl stop slow_once');await_service(guest,'slow_once','stopped',2)
    await_service(guest,'family','running',1)
    deadline=time.monotonic()+10
    family_child=0
    while time.monotonic()<deadline:
        found=re.search(r'^([0-9]+)$',guest.command('cat /run/service-child'),re.M)
        if found:family_child=int(found.group(1));break
        time.sleep(0.05)
    require(family_child>1,'service child did not publish PID')
    guest.command('initctl stop family');await_service(guest,'family','stopped',1)
    contains(guest.command(f'kill -0 {family_child} 2>/dev/null; echo FAMILY_CHILD_STATUS:$?'),'FAMILY_CHILD_STATUS:1')
    print('PASS running once restart and SIGKILL escalation for surviving service-group child',flush=True)

    guest.command("cp /etc/init.conf /tmp/init-saved; printf 'cycle_a once cycle_b /bin/true\\ncycle_b once cycle_a /bin/true\\n' >>/etc/init.conf")
    rejected=guest.command('initctl reload')
    require('ERR invalid configuration/dependency cycle' in rejected,'invalid dependency graph was accepted')
    require(service(guest.command('initctl status'),'probe')[0]=='running','failed reload disturbed live service')
    guest.command('cp /tmp/init-saved /etc/init.conf; rm /tmp/init-saved; initctl reload')
    print('PASS cyclic configuration rejection without dropping live services',flush=True)

    guest.command('initctl restart console')
    guest.expect(timeout=20)
    forced=service(guest.command('initctl status'),'console')
    require(forced[0]=='running' and forced[1]!=console[1] and forced[2]>=2,'TERM-ignoring console did not restart after escalation')
    print('PASS explicit console restart with TERM timeout and SIGKILL escalation',flush=True)

    guest.send(b'exit\n');guest.expect(timeout=20)
    restarted=service(guest.command('initctl status'),'console')
    require(restarted[0]=='running' and restarted[1]!=forced[1] and restarted[2]>forced[2],'console did not restart on logout')
    contains(guest.command('echo INIT_SURVIVED_LOGOUT'),'INIT_SURVIVED_LOGOUT')
    print('PASS shell logout, controlling-terminal release and console respawn',flush=True)
    guest.send(b'initctl poweroff\n')
    require(guest.wait_exit()==0,'supervised shutdown did not power off QEMU')
    print('PASS PID 1 controlled shutdown',flush=True)


def main() -> int:
    root=Path(__file__).resolve().parent.parent
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument('elf',nargs='?',type=Path,default=root/'build/kernel.elf')
    parser.add_argument('--qemu',default=os.environ.get('QEMU','qemu-system-aarch64'))
    parser.add_argument('--timeout',type=float,default=40)
    parser.add_argument('--log',type=Path,default=root/'build/init-uart.log')
    args=parser.parse_args();qemu=shutil.which(args.qemu);require(qemu is not None,'QEMU missing')
    command=[qemu,'-machine','virt,secure=off,virtualization=off,gic-version=2','-cpu','cortex-a53','-m','2048M','-smp','1',
             '-display','none','-monitor','none','-serial','stdio','-nic','none',
             '-global','virtio-mmio.force-legacy=false','-device','virtio-rng-device','-kernel',str(args.elf.resolve())]
    guest=SerialGuest(command,b'/ # ',args.timeout)
    try:
        run_suite(guest);print('ALL INIT TESTS PASSED',flush=True);return 0
    except (TestFailure,OSError) as error:
        print(f'FAIL {error}',file=sys.stderr);print(normalized(bytes(guest.transcript[-12000:])),file=sys.stderr);return 1
    finally:
        guest.close();args.log.parent.mkdir(parents=True,exist_ok=True);args.log.write_text(normalized(bytes(guest.transcript)))
if __name__=='__main__':raise SystemExit(main())
