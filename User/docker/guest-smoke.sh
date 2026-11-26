#!/bin/sh
# Run only after the actual Engine is listening. No daemon emulator or host API.
set -eu
export PATH=/bin:/sbin DOCKER_HOST=unix:///run/docker.sock
engine=$(/bin/docker info --format '{{.ServerVersion}} {{.Driver}} {{.CgroupDriver}} {{.CgroupVersion}}')
printf '%s\n' "$engine"
if [ "$engine" != '29.10.1 vfs cgroupfs 1' ]; then
    echo 'Unexpected Engine version, storage driver or cgroup profile.' >&2
    exit 1
fi
/bin/docker import /share/docker/kamome-busybox-rootfs.tar kamome/busybox:smoke
test ! -e /container-wrote
echo host-only >/kamome-host-sentinel
host_name=$(uname -n)
if container_output=$(/bin/docker run --name kamome-smoke --network none --hostname kamome-container \
    --cap-drop ALL --security-opt seccomp=unconfined \
    kamome/busybox:smoke /bin/busybox sh /smoke.sh); then
    printf '%s\n' "$container_output"
else
    status=$?
    printf '%s\n' "$container_output"
    exit "$status"
fi
for marker in CONTAINER_PID1_OK CONTAINER_ROOT_ISOLATED CONTAINER_HOSTNAME_OK KAMOME_DOCKER_CONTAINER_OK; do
    if ! printf '%s\n' "$container_output" | grep -Fx "$marker" >/dev/null; then
        echo "Container did not report $marker." >&2
        exit 1
    fi
done
test ! -e /container-wrote
test "$(uname -n)" = "$host_name"
test "$(/bin/docker inspect --format '{{.State.ExitCode}}' kamome-smoke)" = 0
/bin/docker rm kamome-smoke
set +e
/bin/docker run --rm --network none --cap-drop ALL --security-opt seccomp=unconfined \
    kamome/busybox:smoke /bin/busybox sh -c 'exit 37'
status=$?
set -e
test "$status" -eq 37
/bin/docker run -d --name kamome-service --network none --hostname kamome-service \
    --cap-drop ALL --security-opt seccomp=unconfined kamome/busybox:smoke \
    /bin/busybox sh -c 'echo KAMOME_SERVICE_READY; trap "exit 0" TERM; while :; do /bin/busybox sleep 1; done'
exec_check='test "$(/bin/busybox uname -n)" = kamome-service && test ! -e /kamome-host-sentinel && echo container-only >/exec-wrote && echo KAMOME_EXEC_NAMESPACE_OK'
check_exec() {
    if exec_output=$(/bin/docker exec kamome-service /bin/busybox sh -c "$exec_check"); then
        printf '%s\n' "$exec_output"
    else
        status=$?
        printf '%s\n' "$exec_output"
        exit "$status"
    fi
    if ! printf '%s\n' "$exec_output" | grep -Fx KAMOME_EXEC_NAMESPACE_OK >/dev/null; then
        echo 'docker exec did not report KAMOME_EXEC_NAMESPACE_OK.' >&2
        exit 1
    fi
}
check_exec
test ! -e /exec-wrote
test "$(uname -n)" = "$host_name"
if service_logs=$(/bin/docker logs kamome-service); then
    printf '%s\n' "$service_logs" | grep -Fx KAMOME_SERVICE_READY
else
    status=$?
    printf '%s\n' "$service_logs"
    exit "$status"
fi
/bin/docker stop -t 5 kamome-service
test "$(/bin/docker inspect --format '{{.State.Status}} {{.State.ExitCode}}' kamome-service)" = 'exited 0'
/bin/docker start kamome-service
check_exec
/bin/docker rm -f kamome-service
test -z "$(/bin/docker ps -aq --filter name=kamome-service)"
rm -f /kamome-host-sentinel
echo KAMOME_DOCKER_BOUNDED_SMOKE_PASSED
