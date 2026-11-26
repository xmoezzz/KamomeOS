#!/usr/bin/env python3
"""Run unmodified Go runtime/stdlib programs on the actual Kamome kernel."""
from __future__ import annotations
import argparse
import os
from pathlib import Path
import re
import shutil
import sys
from test_qemu import SerialGuest, TestFailure, free_bytes, normalized, require

MARKERS={
    'memory':'PASS GO heap allocation, garbage collection, scavenging and zeroed reuse',
    'threads':'PASS GO goroutines, channels, atomics and four independent OS threads',
    'time':'PASS GO monotonic timers, timer reuse and os/signal delivery',
    'files':'PASS GO filesystem, directory iteration, metadata and crypto/rand',
    'process':'PASS GO os/exec, descriptor pipes and child exit status',
    'http':'PASS GO net/http over Unix sockets, JSON, large streaming body and shutdown',
    'tcp':'PASS GO net/http over IPv4 loopback, JSON, large streaming body and shutdown',
    'proc':'PASS GO live proc metadata, VM maps, readonly mounts and shared snapshot offsets',
    'flock':'PASS GO flock contention, shared locks, dup lifetime, upgrade and blocking wakeup',
}

def pages(text:str)->int:
    match=re.search(r'\bused_pages=(\d+)',text)
    require(match is not None,'missing VM accounting')
    return int(match.group(1))

def main()->int:
    root=Path(__file__).resolve().parent.parent
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument('kernel',nargs='?',type=Path,default=root/'build/kernel.elf')
    parser.add_argument('--qemu',default=os.environ.get('QEMU','qemu-system-aarch64'))
    parser.add_argument('--timeout',type=float,default=90)
    parser.add_argument('--cycles',type=int,default=2)
    parser.add_argument('--mode',choices=['all','hello',*MARKERS],default='all')
    parser.add_argument('--log',type=Path,default=root/'build/go-uart.log')
    args=parser.parse_args()
    require(args.cycles>0,'cycles must be positive')
    qemu=shutil.which(args.qemu);require(qemu is not None,'QEMU is missing')
    guest=SerialGuest([qemu,'-machine','virt,secure=off,virtualization=off,gic-version=2',
        '-cpu','cortex-a53','-m','2048M','-smp','1','-display','none','-monitor','none',
        '-serial','stdio','-nic','none','-global','virtio-mmio.force-legacy=false',
        '-device','virtio-rng-device','-append','kamome.rescue=1','-kernel',str(args.kernel)],
        b'kamome> ',args.timeout)
    try:
        boot=guest.expect();require('SELFTEST PASS' in boot,'boot selftests failed')
        initial_pages=pages(guest.command('vm'));initial_heap=free_bytes(guest.command('mem'))
        for cycle in range(args.cycles):
            hello=guest.command('run /bin/go-hello')
            require('GO HELLO PASS go1.27.4 linux/arm64' in hello.splitlines(),'Go runtime startup did not complete')
            require(re.search(r'process \d+ exited status=0',hello) is not None,'Go hello exited unsuccessfully')
            if args.mode!='hello':
                output=guest.command('run /bin/go-runtime-test'+('' if args.mode=='all' else ' '+args.mode))
                require('GO FAIL:' not in output and 'fatal error:' not in output and 'panic:' not in output,'Go test failed')
                for name,marker in MARKERS.items():
                    if args.mode in ('all',name):require(marker in output.splitlines(),f'missing {name} success marker')
                require('GO RUNTIME TESTS PASSED' in output.splitlines(),'Go runtime test did not complete')
                require(re.search(r'process \d+ exited status=0',output) is not None,'Go test exited unsuccessfully')
            guest.command('sleep 20')
            require(pages(guest.command('vm'))==initial_pages,'Go process leaked physical pages')
            require(free_bytes(guest.command('mem'))==initial_heap,'Go process leaked heap allocations')
            require(re.search(r'(?m)^\d+ \d+ (?:live|stopped|zombie) ',guest.command('processes')) is None,'Go process left tasks behind')
            print(f'PASS actual Go {args.mode} and exact resource recovery, cycle {cycle+1}',flush=True)
        guest.send(b'shutdown\n');require(guest.wait_exit()==0,'QEMU poweroff failed')
        print('ALL GO TESTS PASSED',flush=True);return 0
    finally:
        guest.close();args.log.parent.mkdir(parents=True,exist_ok=True)
        args.log.write_text(normalized(bytes(guest.transcript)))

if __name__=='__main__':
    try:raise SystemExit(main())
    except (TestFailure,OSError) as error:
        print(f'FAIL {error}',file=sys.stderr);raise SystemExit(1)
