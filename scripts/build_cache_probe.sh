#!/usr/bin/env bash
# Build actual KF6 cache, Qt/ICU timezone and libpulse regressions with pinned headers.
set -euo pipefail
cd "$(dirname "$0")/.."
: "${CLANG:?Set CLANG to a cross-capable Clang executable}"
cache_root="$(pwd)"
cache_out="$cache_root/build/cache-probe"
cache_sysroot="$cache_root/build/desktop/sysroot"
cache_builtins="$cache_root/build/upstream/builtins/libclang_rt.builtins-aarch64.a"

python3 - <<'PY'
from pathlib import Path
import hashlib,json,sys,urllib.request
sys.path.insert(0,'scripts')
from fetch_desktop import extract
root=Path.cwd()
for lock in ('HEADERS.json','PULSE_HEADERS.json'):
    metadata=json.loads((root/'ThirdParty/cache-probe'/lock).read_text())
    archive=root/metadata['path']
    if archive.exists():
        data=archive.read_bytes()
    else:
        with urllib.request.urlopen(metadata['url'],timeout=30) as response:
            data=response.read()
    if len(data)!=metadata['bytes'] or hashlib.sha256(data).hexdigest()!=metadata['sha256']:
        raise SystemExit(metadata['package']+' development-header archive identity mismatch')
    if not archive.exists():
        archive.parent.mkdir(parents=True,exist_ok=True)
        temporary=archive.with_suffix('.tmp')
        temporary.write_bytes(data)
        temporary.replace(archive)
    extract(archive,root/'build/cache-probe/headers')
PY

cache_cxx_include="$(python3 - <<'PY'
from pathlib import Path
paths=sorted(Path('build/desktop/sysroot/usr/include/c++').iterdir())
if len(paths)!=1:raise SystemExit('Expected one pinned libstdc++ header version')
print(paths[0].resolve())
PY
)"
cache_cxx_target="$cache_cxx_include/aarch64-alpine-linux-musl"
test -f "$cache_out/headers/usr/include/KF6/KCoreAddons/kshareddatacache.h"
test -f "$cache_sysroot/usr/include/qt6/QtCore/QCoreApplication"
test -f "$cache_sysroot/usr/lib/libKF6CoreAddons.so.6"
test -f "$cache_sysroot/usr/include/unicode/tznames.h"
test -f "$cache_sysroot/usr/lib/libicui18n.so.76"
test -f "$cache_sysroot/usr/lib/libicuuc.so.76"
test -f "$cache_sysroot/usr/lib/libicudata.so.76"
test -f "$cache_out/headers/usr/include/pulse/pulseaudio.h"
test -f "$cache_sysroot/usr/lib/libpulse.so.0"
test -d "$cache_cxx_target"
"$CLANG" --target=aarch64-linux-musl --sysroot="$cache_sysroot" \
    -mcpu=cortex-a53 -mno-outline-atomics -fuse-ld=lld -nostdlib -nostdinc++ \
    -std=c++17 -Os -fPIE -pie -Wall -Wextra -Werror \
    -isystem "$cache_cxx_include" -isystem "$cache_cxx_target" \
    -isystem "$cache_sysroot/usr/include/qt6" \
    -isystem "$cache_sysroot/usr/include/qt6/QtCore" \
    -isystem "$cache_out/headers/usr/include/KF6/KCoreAddons" \
    -isystem "$cache_out/headers/usr/include" \
    "$cache_sysroot/usr/lib/Scrt1.o" "$cache_sysroot/usr/lib/crti.o" \
    User/desktop/cache_probe.cpp -L"$cache_sysroot/usr/lib" -L"$cache_sysroot/lib" \
    -l:libKF6CoreAddons.so.6 -lQt6Core \
    -l:libicui18n.so.76 -l:libicuuc.so.76 -l:libicudata.so.76 \
    -l:libpulse.so.0 \
    -lstdc++ -l:libgcc_s.so.1 -lm -lc "$cache_builtins" \
    "$cache_sysroot/usr/lib/crtn.o" \
    -Wl,--dynamic-linker,/lib/ld-musl-aarch64.so.1 \
    -Wl,-rpath-link,"$cache_sysroot/usr/lib:$cache_sysroot/usr/lib/pulseaudio:$cache_sysroot/lib" \
    -Wl,-z,max-page-size=4096 -Wl,--build-id=none -Wl,-z,relro -Wl,-z,now \
    -o "$cache_out/kamome-cache-probe"
python3 - <<'PY'
from pathlib import Path
import hashlib,json
root=Path.cwd()
def identity(relative):
    data=(root/relative).read_bytes()
    return {'path':relative,'bytes':len(data),'sha256':hashlib.sha256(data).hexdigest()}
binary=identity('build/cache-probe/kamome-cache-probe')
binary['mode']=0o755
manifest={'schema':1,'files':{'/usr/bin/kamome-cache-probe':binary},
          'build_inputs':[identity(p) for p in ('User/desktop/cache_probe.cpp',
                         'scripts/build_cache_probe.sh','ThirdParty/cache-probe/HEADERS.json',
                         'ThirdParty/cache-probe/PULSE_HEADERS.json',
                         'ThirdParty/desktop/PACKAGES.json',
                         'build/desktop/sysroot/usr/include/unicode/tznames.h',
                         'build/desktop/sysroot/usr/include/unicode/uvernum.h')],
          'upstream_libraries':[identity('build/desktop/sysroot/usr/lib/'+name) for name in
                         ('libicui18n.so.76.1','libicuuc.so.76.1','libicudata.so.76.1')],
          'note':'Real upstream KF6 cache, Qt 6.8.3 default UTC, ICU 76.1 timezone and libpulse 17.0 client regressions; file, anonymous, timezone and pulse modes require guest execution.'}
manifest['upstream_libraries'].extend(identity(p) for p in
    ('build/desktop/sysroot/usr/lib/libpulse.so.0.24.3',
     'build/desktop/sysroot/usr/lib/pulseaudio/libpulsecommon-17.0.so'))
(root/'build/cache-probe/manifest.json').write_text(json.dumps(manifest,indent=2)+'\n')
PY
printf 'Built actual KF6 cache, Qt/ICU timezone and libpulse guest probe; all four modes still require guest execution.\n'
