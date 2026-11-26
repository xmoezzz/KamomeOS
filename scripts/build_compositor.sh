#!/usr/bin/env bash
# Build the actual Qt Wayland server against the pinned AArch64 Qt libraries.
set -euo pipefail
cd "$(dirname "$0")/.."
root="$(pwd)"
: "${CLANG:?Set CLANG to a cross-capable Clang executable}"
compositor_sysroot="$root/build/desktop/sysroot"
compositor_out="$root/build/compositor"
compositor_builtins="$root/build/upstream/builtins/libclang_rt.builtins-aarch64.a"
compositor_headers="$compositor_sysroot/usr/include/qt6"
if [[ ! -f "$compositor_headers/QtQml/QQmlApplicationEngine" ]]; then
    compositor_headers="$compositor_out/devel/usr/include/qt6"
fi
test -f "$compositor_headers/QtQml/QQmlApplicationEngine"
test -f "$compositor_headers/QtQuick/QQuickWindow"
test -f "$compositor_sysroot/usr/lib/libQt6Qml.so.6"
mkdir -p "$compositor_out"
cp "$compositor_sysroot/usr/lib/qt6/plugins/platforms/libqlinuxfb.so" "$compositor_out/libqlinuxfb.so"
compositor_cxx_include="$(python3 - <<'PY'
from pathlib import Path
paths=sorted(Path('build/desktop/sysroot/usr/include/c++').iterdir())
if len(paths)!=1: raise SystemExit('Expected one pinned libstdc++ header version')
print(paths[0].resolve())
PY
)"
compositor_cxx_target="$compositor_cxx_include/aarch64-alpine-linux-musl"
test -d "$compositor_cxx_target"
"$CLANG" --target=aarch64-linux-musl --sysroot="$compositor_sysroot" \
    -mcpu=cortex-a53 -mno-outline-atomics -fuse-ld=lld -nostdlib -nostdinc++ \
    -std=c++17 -Os -fPIE -pie -Wall -Wextra -Werror \
    -isystem "$compositor_cxx_include" -isystem "$compositor_cxx_target" \
    -isystem "$compositor_sysroot/usr/include/qt6" \
    -isystem "$compositor_sysroot/usr/include/qt6/QtCore" \
    -isystem "$compositor_sysroot/usr/include/qt6/QtGui" \
    -isystem "$compositor_headers" \
    -isystem "$compositor_headers/QtQml" -isystem "$compositor_headers/QtQuick" \
    "$compositor_sysroot/usr/lib/Scrt1.o" "$compositor_sysroot/usr/lib/crti.o" \
    User/desktop/native_compositor.cpp -L"$compositor_sysroot/usr/lib" -L"$compositor_sysroot/lib" \
    -l:libQt6Quick.so.6 -l:libQt6Qml.so.6 -lQt6Gui -lQt6Core \
    -lstdc++ -l:libgcc_s.so.1 -lm -lc "$compositor_builtins" \
    "$compositor_sysroot/usr/lib/crtn.o" \
    -Wl,--dynamic-linker,/lib/ld-musl-aarch64.so.1 \
    -Wl,-rpath-link,"$compositor_sysroot/usr/lib:$compositor_sysroot/lib" \
    -Wl,-z,max-page-size=4096 -Wl,--build-id=none -Wl,-z,relro -Wl,-z,now \
    -o "$compositor_out/kamome-native-compositor"
python3 - <<'PY'
from pathlib import Path
import hashlib,json
root=Path.cwd()
entries={
 '/usr/bin/kamome-native-compositor': ('build/compositor/kamome-native-compositor',0o755),
 '/share/kamome/NativeCompositor.qml': ('User/desktop/NativeCompositor.qml',0o644),
 '/share/kamome/start-kde.sh': ('User/desktop/start-kde.sh',0o755),
 '/share/kamome/kde-session.conf': ('User/desktop/kde-session.conf',0o644),
 '/usr/lib/kamome/compositor-plugins/platforms/libqlinuxfb.so':
   ('build/compositor/libqlinuxfb.so',0o755),
}
files={}
for name,(relative,mode) in entries.items():
 p=root/relative;data=p.read_bytes()
 files[name]={'path':relative,'mode':mode,'bytes':len(data),'sha256':hashlib.sha256(data).hexdigest()}
(root/'build/compositor/manifest.json').write_text(json.dumps({
 'schema':1,'purpose':'Real Qt Wayland compositor with native LinuxFB output',
 'guest_execution_passed':False,'files':files},indent=2)+'\n')
PY
printf 'Built the real Qt Wayland compositor. Actual guest execution remains required.\n'
