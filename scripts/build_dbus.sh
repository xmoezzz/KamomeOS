#!/usr/bin/env bash
# Build only the client-side authentication fixture and its archive manifest.
# The real Alpine dbus-daemon/dbus-send and libraries come from the desktop sysroot.
set -euo pipefail
cd "$(dirname "$0")/.."
: "${CLANG:?Set CLANG to a cross-capable Clang executable}"
dbus_objcopy="${LLVM_OBJCOPY:-$(dirname "$CLANG")/llvm-objcopy}"
mkdir -p build/dbus
CLANG="$CLANG" User/upstream/clang-musl.sh -std=c11 -Os -Wall -Wextra -Werror \
    User/dbus/auth_probe.c -o build/dbus/dbus-auth-test.unstripped
"$dbus_objcopy" --strip-all build/dbus/dbus-auth-test.unstripped build/dbus/dbus-auth-test
python3 - <<'PY'
from pathlib import Path
import hashlib,json,struct
root=Path.cwd()
binary=root/'build/dbus/dbus-auth-test'; data=binary.read_bytes()
header=struct.unpack_from('<16sHHIQQQIHHHHHH',data)
assert header[0][:6]==b'\x7fELF\x02\x01' and header[1]==2 and header[2]==183
for i in range(header[10]):
    segment=struct.unpack_from('<IIQQQQQQ',data,header[5]+i*header[9])
    assert segment[0] not in (2,3)
    if segment[0]==1: assert segment[1]&3!=3
entries={
 '/usr/libexec/kamome/dbus-auth-test': ('build/dbus/dbus-auth-test',0o755),
 '/share/kamome/dbus-session.conf': ('User/dbus/session.conf',0o644),
}
files={}
for destination,(relative,mode) in entries.items():
    payload=(root/relative).read_bytes()
    files[destination]={'path':relative,'mode':mode,'bytes':len(payload),
                        'sha256':hashlib.sha256(payload).hexdigest()}
(root/'build/dbus/manifest.json').write_text(json.dumps({
    'schema':1,'purpose':'Client authentication probes and real upstream D-Bus session configuration',
    'files':files},indent=2)+'\n')
print('Built D-Bus client fixture and manifest; actual upstream guest execution remains required.')
PY
