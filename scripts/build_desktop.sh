#!/usr/bin/env bash
# Compile the small graphical acceptance app against actual pinned Qt libraries.
set -euo pipefail
cd "$(dirname "$0")/.."
root="$(pwd)"
: "${CLANG:?Set CLANG to a cross-capable Clang executable}"
desktop_sysroot="$root/build/desktop/sysroot"
desktop_out="$root/build/desktop"
desktop_builtins="$root/build/upstream/builtins/libclang_rt.builtins-aarch64.a"
test -f "$desktop_sysroot/usr/include/qt6/QtWidgets/QApplication"
test -f "$desktop_sysroot/usr/lib/libQt6Widgets.so"
desktop_cxx_include="$(python3 - <<'PY'
from pathlib import Path
paths=sorted(Path('build/desktop/sysroot/usr/include/c++').iterdir())
if len(paths)!=1: raise SystemExit('Expected one pinned libstdc++ header version')
print(paths[0].resolve())
PY
)"
desktop_cxx_target="$desktop_cxx_include/aarch64-alpine-linux-musl"
test -d "$desktop_cxx_target"
"$CLANG" --target=aarch64-linux-musl --sysroot="$desktop_sysroot" \
    -mcpu=cortex-a53 -mno-outline-atomics -fuse-ld=lld -nostdlib -nostdinc++ \
    -std=c++17 -Os -fPIE -pie -Wall -Wextra -Werror \
    -isystem "$desktop_cxx_include" -isystem "$desktop_cxx_target" \
    -isystem "$desktop_sysroot/usr/include/qt6" \
    -isystem "$desktop_sysroot/usr/include/qt6/QtCore" \
    -isystem "$desktop_sysroot/usr/include/qt6/QtGui" \
    -isystem "$desktop_sysroot/usr/include/qt6/QtWidgets" \
    "$desktop_sysroot/usr/lib/Scrt1.o" "$desktop_sysroot/usr/lib/crti.o" \
    User/desktop/qt_window.cpp -L"$desktop_sysroot/usr/lib" -L"$desktop_sysroot/lib" \
    -lQt6Widgets -lQt6Gui -lQt6Core -lstdc++ -l:libgcc_s.so.1 -lm -lc "$desktop_builtins" \
    "$desktop_sysroot/usr/lib/crtn.o" \
    -Wl,--dynamic-linker,/lib/ld-musl-aarch64.so.1 \
    -Wl,-rpath-link,"$desktop_sysroot/usr/lib:$desktop_sysroot/lib" \
    -Wl,-z,max-page-size=4096 -Wl,--build-id=none -Wl,-z,relro -Wl,-z,now \
    -o "$desktop_out/kamome-qt-check"
python3 - <<'PY'
from pathlib import Path
import hashlib,json
root=Path.cwd()
entries={
 '/usr/bin/kamome-qt-check': ('build/desktop/kamome-qt-check',0o755),
 '/share/kamome/start-qt.sh': ('User/desktop/start-qt.sh',0o755),
 '/etc/fonts/kamome-fonts.conf': ('User/desktop/kamome-fonts.conf',0o644),
 '/usr/share/applications/org.kamome.RuntimeCheck.desktop': ('User/desktop/org.kamome.RuntimeCheck.desktop',0o644),
}
files={}
for name,(relative,mode) in entries.items():
 p=root/relative;data=p.read_bytes()
 files[name]={'path':relative,'mode':mode,'bytes':len(data),'sha256':hashlib.sha256(data).hexdigest()}
(root/'build/desktop/application-manifest.json').write_text(json.dumps({'schema':1,'files':files},indent=2)+'\n')
PY
printf 'Built the real dynamically linked Qt application. Guest execution is still required.\n'
