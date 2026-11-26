#!/usr/bin/env python3
"""Exercise pinned upstream Docker on the actual Kamome AArch64 kernel.

Phases are deliberately separate: --version is ELF/Go startup, info is an
Engine API check, and only container execution plus isolation assertions is a
container pass. No host Docker, Linux guest, replacement daemon, or canned API.
Exit 77 with --allow-blocked means an observed prerequisite blocked the test.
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
from test_qemu import SerialGuest, TestFailure, normalized, require

ROOT = Path(__file__).resolve().parent.parent
VERSIONS = (
    ('docker', '--version', r'Docker version 29\.10\.1\b'),
    ('dockerd', '--version', r'Docker version 29\.10\.1\b'),
    ('containerd', '--version', r'containerd.*\bv2\.4\.2\b'),
    ('runc', '--version', r'runc version 1\.5\.3\b'),
)
EXECUTABLES={'docker':'/bin/docker','dockerd':'/sbin/dockerd','containerd':'/bin/containerd','runc':'/sbin/runc'}

def shell(guest: SerialGuest, command: str) -> tuple[int, str]:
    output = guest.command(command + "; printf '\\nDOCKER_COMMAND_RC:%s\\n' $?")
    statuses = re.findall(r'^DOCKER_COMMAND_RC:(\d+)\s*$', output, re.M)
    require(bool(statuses), f'missing shell command exit status: {output[-2000:]}')
    return int(statuses[-1]), output

def checked(guest: SerialGuest, command: str, label: str) -> str:
    status, output = shell(guest, command)
    require(status == 0, f'{label} exited {status}: {output[-4000:]}')
    return output

def check_kernel_events(guest: SerialGuest, report: dict) -> None:
    events = [line for line in normalized(bytes(guest.transcript)).splitlines()
              if re.match(r'^(?:USER FAULT\b|OOM:|PANIC\b)', line)]
    report['unexpected_kernel_events'] = events
    require(not events, 'upstream runtime helpers must complete without faults or OOM: ' + '\n'.join(events))

def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('kernel', nargs='?', type=Path, default=ROOT/'build/kernel.elf')
    parser.add_argument('--qemu', default=os.environ.get('QEMU','qemu-system-aarch64'))
    parser.add_argument('--timeout', type=float, default=60)
    parser.add_argument('--phase', choices=('versions','daemon','container'), default='container')
    parser.add_argument('--allow-blocked', action='store_true')
    parser.add_argument('--trace-oci', action='store_true', help='trace actual runc/shim SVC requests and returns')
    parser.add_argument('--fixture', default='/share/docker/kamome-busybox-rootfs.tar')
    parser.add_argument('--log', type=Path, default=ROOT/'build/docker-uart.log')
    parser.add_argument('--report', type=Path, default=ROOT/'build/docker-report.json')
    args = parser.parse_args()
    report: dict = {'kernel':str(args.kernel.resolve()), 'execution_environment':'Kamome AArch64 EL0 under system QEMU',
        'requested_phase':args.phase, 'docker_version':'29.10.1', 'phases':{},
        'container_passed':False, 'scope':{'storage':'vfs','network':'none','cgroups':'v1 devices',
        'container_capabilities':'all dropped','seccomp':'explicitly unconfined for this bounded smoke'}}
    guest = None
    in_shell = False
    daemon_started = False
    current = 'boot'
    try:
        require(args.kernel.is_file(), f'kernel missing: {args.kernel}')
        report['kernel_sha256'] = hashlib.sha256(args.kernel.read_bytes()).hexdigest()
        qemu = shutil.which(args.qemu)
        require(qemu is not None, 'QEMU is missing')
        command = [qemu,'-machine','virt,secure=off,virtualization=off,gic-version=2',
            '-cpu','cortex-a53','-m','2048M','-smp','1','-display','none','-monitor','none',
            '-serial','stdio','-nic','none','-global','virtio-mmio.force-legacy=false',
            '-device','virtio-rng-device','-append','kamome.rescue=1'+(' kamome.trace=oci' if args.trace_oci else ''),'-kernel',str(args.kernel)]
        guest = SerialGuest(command, b'kamome> ', args.timeout)
        boot = guest.expect()
        require('Kamome' in boot and 'SELFTEST PASS' in boot, 'actual Kamome boot selftests did not complete')
        report['phases']['boot'] = {'status':'passed'}
        for binary, flag, expected in VERSIONS:
            current = 'version:'+binary
            output = guest.command('run '+EXECUTABLES[binary]+' '+flag)
            require(re.search(expected, output) is not None, f'{binary} did not report pinned upstream version: {output[-3000:]}')
            require(re.search(r'process \d+ exited status=0', output) is not None, f'{binary} did not exit successfully: {output[-3000:]}')
            report['phases'][current] = {'status':'passed','output':output}
            print(f'PASS Kamome executed upstream {binary} {flag}; container support not inferred', flush=True)
        if args.phase == 'versions':
            check_kernel_events(guest, report)
            guest.send(b'shutdown\n')
            require(guest.wait_exit()==0, 'QEMU shutdown failed')
            report['result']='requested_version_checks_passed'
            return 0
        current = 'guest-shell'
        guest.send(b'sh\n')
        guest.prompt=b'/ # '
        guest.expect()
        in_shell=True
        checked(guest, "export PATH=/bin:/sbin DOCKER_HOST=unix:///run/docker.sock; mkdir -p /run /var/lib/docker /etc/docker", 'prepare daemon directories')
        configuration = json.dumps(json.loads((ROOT/'User/docker/daemon.json').read_text()), separators=(',',':'))
        checked(guest, 'printf %s '+shlex.quote(configuration)+' >/etc/docker/daemon.json', 'write explicit daemon configuration')
        current = 'daemon-config'
        output=checked(guest, '/sbin/dockerd --validate --config-file=/etc/docker/daemon.json', 'upstream dockerd validates configuration')
        report['phases'][current]={'status':'passed','output':output}
        current='daemon-start'
        checked(guest, '/sbin/dockerd --debug --config-file=/etc/docker/daemon.json >/tmp/dockerd.log 2>&1 & echo $! >/run/smoke-dockerd.pid', 'start actual dockerd')
        daemon_started=True
        ready=False
        for attempt in range(20):
            status,_=shell(guest, 'test -S /run/docker.sock')
            if status==0: ready=True;break
            status,_=shell(guest, 'kill -0 "$(cat /run/smoke-dockerd.pid)"')
            if status!=0:break
            checked(guest, 'sleep 1', 'wait for daemon socket')
            if attempt % 5 == 4: print('Waiting for real Docker Unix socket in Kamome...', flush=True)
        _,daemon_log=shell(guest,'cat /tmp/dockerd.log')
        report['daemon_log']=daemon_log
        require(ready, 'dockerd failed to publish its Unix socket; actual daemon log: '+daemon_log[-6000:])
        current='engine-api'
        info=None
        output=''
        # dockerd creates the socket inode before initialization/containerd is
        # complete. Only an actual successful Engine response establishes ready.
        for attempt in range(20):
            status,output=shell(guest, "/bin/docker -H unix:///run/docker.sock info --format '{{json .}}'")
            if status==0:
                for line in output.splitlines():
                    try:
                        value=json.loads(line)
                        if isinstance(value,dict) and 'ServerVersion' in value:info=value
                    except json.JSONDecodeError:pass
                if info is not None:break
            status,_=shell(guest, 'kill -0 "$(cat /run/smoke-dockerd.pid)"')
            if status!=0:break
            checked(guest,'sleep 1','wait for actual Docker Engine API')
            if attempt % 5 == 4:print('Waiting for a successful real Engine API response...',flush=True)
        if info is None:
            _,daemon_log=shell(guest,'cat /tmp/dockerd.log')
            report['daemon_log']=daemon_log
            require(False,'Engine API never became ready; CLI: '+output[-2500:]+'; daemon: '+daemon_log[-6000:])
        require(info.get('ServerVersion')=='29.10.1', 'info did not return the pinned real Engine version')
        require(info.get('Driver')=='vfs' and info.get('CgroupDriver')=='cgroupfs' and info.get('CgroupVersion')=='1',
                'daemon ignored required storage/cgroup profile')
        report['phases'][current]={'status':'passed','info':info}
        print('PASS real Docker Engine API on Kamome; container execution still unproven',flush=True)
        if args.phase=='daemon':
            check_kernel_events(guest, report)
            report['result']='requested_daemon_api_checks_passed'
            return 0
        current='image-import'
        checked(guest, 'test -r '+shlex.quote(args.fixture), 'offline import fixture exists in guest')
        output=checked(guest, '/bin/docker import '+shlex.quote(args.fixture)+' kamome/busybox:smoke', 'import actual BusyBox rootfs through Engine API')
        require(re.search(r'^sha256:[0-9a-f]{64}\s*$',output,re.M) is not None, 'docker import did not return a real image digest')
        report['phases'][current]={'status':'passed','output':output}
        print('PASS real Docker image import through the Kamome Engine',flush=True)
        checked(guest, 'echo host-only >/kamome-host-sentinel && test -f /kamome-host-sentinel && uname -n >/tmp/host-name-before', 'prepare isolation witnesses')
        current='container-isolation'
        run='/bin/docker run --name kamome-smoke --network none --hostname kamome-container --cap-drop ALL --security-opt seccomp=unconfined kamome/busybox:smoke /bin/busybox sh /smoke.sh'
        output=checked(guest,run,'actual OCI container execution')
        for marker in ('CONTAINER_PID1_OK','CONTAINER_ROOT_ISOLATED','CONTAINER_HOSTNAME_OK','KAMOME_DOCKER_CONTAINER_OK'):
            require(marker in output.splitlines(), 'container did not prove '+marker)
        checked(guest, 'test ! -e /container-wrote && test "$(uname -n)" = "$(cat /tmp/host-name-before)"', 'host filesystem and UTS remain isolated')
        checked(guest, "/bin/docker inspect --format '{{.State.ExitCode}}' kamome-smoke | grep '^0$'", 'Engine recorded successful container exit')
        checked(guest,'/bin/docker rm kamome-smoke','remove container through actual Engine')
        report['phases'][current]={'status':'passed','output':output}
        print('PASS actual container program, PID1 and root/UTS isolation',flush=True)
        current='container-exit-status'
        status,output=shell(guest,'/bin/docker run --rm --network none --cap-drop ALL --security-opt seccomp=unconfined kamome/busybox:smoke /bin/busybox sh -c "exit 37"')
        require(status==37,'container exit37 was not propagated by real Docker CLI: '+output[-2000:])
        report['phases'][current]={'status':'passed','output':output}
        print('PASS Docker CLI propagated actual container exit37',flush=True)
        current='container-lifecycle'
        service_command='echo KAMOME_SERVICE_READY; trap "exit 0" TERM; while :; do /bin/busybox sleep 1; done'
        checked(guest, '/bin/docker run -d --name kamome-service --network none --hostname kamome-service '
                '--cap-drop ALL --security-opt seccomp=unconfined kamome/busybox:smoke '
                '/bin/busybox sh -c '+shlex.quote(service_command), 'start an actual detached service container')
        report['memory_before_exec']=checked(guest,
            'cat /proc/meminfo; cat /proc/$(cat /run/smoke-dockerd.pid)/status',
            'capture actual allocator totals and daemon resident memory before exec')
        exec_command='test "$(/bin/busybox uname -n)" = kamome-service && test ! -e /kamome-host-sentinel && '
        exec_command+='echo container-only >/exec-wrote && echo KAMOME_EXEC_NAMESPACE_OK'
        output=checked(guest,'/bin/docker exec kamome-service /bin/busybox sh -c '+shlex.quote(exec_command),
                       'docker exec enters the running container namespaces')
        require('KAMOME_EXEC_NAMESPACE_OK' in output.splitlines(), 'docker exec did not prove namespace entry')
        print('PASS docker exec entered the running container namespaces',flush=True)
        checked(guest,'test ! -e /exec-wrote && test "$(uname -n)" = "$(cat /tmp/host-name-before)"',
                'docker exec preserves host filesystem and UTS isolation')
        logs=checked(guest,'/bin/docker logs kamome-service','read actual container logs')
        require('KAMOME_SERVICE_READY' in logs.splitlines(), 'container logs did not contain the executed service output')
        checked(guest,'/bin/docker stop -t 5 kamome-service','stop the service with SIGTERM')
        checked(guest,"/bin/docker inspect --format '{{.State.Status}} {{.State.ExitCode}}' kamome-service | grep '^exited 0$'",
                'the service handled SIGTERM and exited successfully')
        checked(guest,'/bin/docker start kamome-service','restart the existing container')
        restarted=checked(guest,'/bin/docker exec kamome-service /bin/busybox sh -c '+shlex.quote(exec_command),
                          'exec into the restarted container')
        require('KAMOME_EXEC_NAMESPACE_OK' in restarted.splitlines(), 'restarted container namespace entry failed')
        checked(guest,'/bin/docker rm -f kamome-service','force-remove the running service container')
        checked(guest,'test -z "$(/bin/docker ps -aq --filter name=kamome-service)"',
                'the removed service is absent from actual Engine state')
        report['phases'][current]={'status':'passed','output':output,'logs':logs,'restarted_output':restarted}
        check_kernel_events(guest, report)
        report['container_passed']=True
        report['result']='bounded_container_smoke_passed'
        print('PASS actual Docker/containerd/runc container, PID1, root/UTS isolation, exit status, exec, logs, stop/start and removal in Kamome',flush=True)
        return 0
    except (TestFailure,OSError,ValueError) as error:
        report['phases'][current]={'status':'blocked' if args.allow_blocked else 'failed','reason':str(error)}
        report['result']='blocked' if args.allow_blocked else 'failed'
        print(('BLOCKED ' if args.allow_blocked else 'FAIL ')+current+': '+str(error),file=sys.stderr,flush=True)
        return 77 if args.allow_blocked else 1
    finally:
        if guest is not None:
            if in_shell and daemon_started and guest.process.poll() is None:
                try:
                    guest.command('kill "$(cat /run/smoke-dockerd.pid)"',timeout=5)
                    _,report['daemon_log_final']=shell(guest,'cat /tmp/dockerd.log')
                except (TestFailure,OSError):pass
            guest.close()
            args.log.parent.mkdir(parents=True,exist_ok=True)
            args.log.write_text(normalized(bytes(guest.transcript)))
        args.report.parent.mkdir(parents=True,exist_ok=True)
        args.report.write_text(json.dumps(report,indent=2)+'\n')

if __name__=='__main__':raise SystemExit(main())
