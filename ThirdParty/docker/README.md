# Pinned upstream Docker inputs

This directory records the actual upstream binaries used for Kamome guest
compatibility work. The archive is downloaded into `build/docker/`; the source
project does not contain a second 191 MB copy of the executables.

`SOURCES.json` pins Docker **29.10.1**, its official AArch64 static archive,
publisher SHA-256, each original executable's SHA-256 and ELF layout, and the
source releases or revisions identified from the executable build metadata.

The pinned archive is:

```
https://download.docker.com/linux/static/stable/aarch64/docker-29.10.1.tgz
SHA-256 a38c8a9ef6d17bce07499bfd3a3688542274769dc3b4f75c06ea2705fe65053e
70,732,729 bytes
```

The SHA-256 was checked against Docker's adjacent `.sha256` publication. The
fetch script subsequently checks this pinned digest, original sizes, archive
member paths/types, and every executable digest before making inputs available.

| Component | Upstream version / source |
|---|---|
| Docker CLI | 29.10.1, `docker/cli` tag `v29.10.1`, build revision `c48360f` |
| Docker Engine and proxy | 29.10.1, `moby/moby` revision `54cd494d0b39abfc7a958fcc876f706271f8b909` |
| containerd, ctr, shim | 2.4.2, revision `b7a25261e029d68978bbf290df0a62fc819b3c51` |
| runc | 1.5.3, revision `46365c62967c76a765a5e347f48f0c7b3b571fe9` |
| Go runtime in these Go executables | 1.27.4 |
| docker-init / Tini | 0.19.0, build revision `de40ad0` |

Moby's Docker release tags use the `docker-v29...` convention. The manifest uses
the exact Engine revision from its Go build metadata, so it does not rely on a
nonexistent Moby `v29.10.1` tag.

The `licenses/` directory contains upstream project licenses and notices fetched
from these releases. The source manifest points to their corresponding source
archives. These are project-level notices, not a complete inventory of every
transitive Go/C library embedded in the static executables.

## Build input preparation

```
python3 scripts/fetch_docker.py
python3 scripts/fetch_docker.py --offline
CLANG=/path/to/clang DOCKER_OFFLINE=1 bash User/docker/build.sh
```

The last command requires the already built `build/upstream/busybox.elf` for the
offline rootfs fixture. It produces `build/docker-images.o` and
`build/docker-blobs.o`, including the real upstream executable bytes and the
guest test assets. Component selection is available through, for example,
`--components cli daemon containerd shim runc init proxy`.

`llvm-objcopy --strip-all` removes nonloadable metadata. The embedding script
compares ELF entry/type/machine and all load headers; it then byte-compares every
loadable segment. Only section-table location/count fields in the ELF header
may differ. Instructions, program data, relocation tables, segment addresses,
and permissions must remain unchanged.

The build does not run a host Docker daemon. Downloading or embedding these
files is not evidence that Kamome can run containers. The guest acceptance
phases and their limits are described in `docs/DOCKER.md`.
