#!/bin/sh
# Optional foreground service; the default init configuration does not start it.
set -eu
export PATH=/bin:/sbin
for executable in /sbin/dockerd /bin/containerd /bin/containerd-shim-runc-v2 /sbin/runc /sbin/docker-init; do
    if [ ! -x "$executable" ]; then
        echo "Missing Docker executable: $executable; rebuild with KAMOME_DOCKER_COMPONENTS=all." >&2
        exit 1
    fi
done
test -r /share/docker/daemon.json
mkdir -p /run /var/lib/docker /etc/docker
exec /sbin/dockerd --debug --config-file=/share/docker/daemon.json
