#!/usr/bin/env bash
# Build the real patched KDE KWayland library in an isolated target directory.
set -euo pipefail
cd "$(dirname "$0")/.."
: "${CLANG:?Set CLANG to a cross-capable Clang executable}"
export CLANG
kw_root="$(pwd)"
kw_out="$kw_root/build/kwayland"
kw_tools="$kw_root/build/kwayland-host-tools"
test -f "$kw_tools/prepared.json"
test -x "$kw_tools/bin/cmake"
test -x "$kw_tools/bin/ninja"
test -x "$kw_tools/bin/moc"
test -x "$kw_root/build/wayland/wayland-scanner"

python3 - <<'PY'
from pathlib import Path
import hashlib,json,os,shutil,subprocess,tarfile,urllib.request

root=Path.cwd()
out=root/'build/kwayland'
prepared=json.loads((root/'build/kwayland-host-tools/prepared.json').read_text())
tools_lock=root/'ThirdParty/kwayland/TOOLS.json'
if prepared['lock_sha256']!=hashlib.sha256(tools_lock.read_bytes()).hexdigest():
    raise SystemExit('Prepared native tools do not match their pinned lock')
metadata=json.loads((root/'ThirdParty/kwayland/SOURCES.json').read_text())
source=metadata['source']
archive=root/source['path']
if not archive.exists():
    archive.parent.mkdir(parents=True,exist_ok=True)
    with urllib.request.urlopen(source['url'],timeout=60) as response:
        payload=response.read()
    if len(payload)!=source['bytes'] or hashlib.sha256(payload).hexdigest()!=source['sha256']:
        raise SystemExit('KWayland source download identity mismatch')
    temporary=archive.with_suffix(archive.suffix+'.tmp')
    temporary.write_bytes(payload)
    temporary.replace(archive)
payload=archive.read_bytes()
if (len(payload)!=source['bytes'] or hashlib.sha256(payload).hexdigest()!=source['sha256']
        or hashlib.sha512(payload).hexdigest()!=source['sha512']):
    raise SystemExit('KWayland source archive identity mismatch')

def reset_directory(path):
    if path.is_symlink(): raise SystemExit(f'Refusing symlink output directory: {path}')
    if path.exists(): shutil.rmtree(path)
    path.mkdir(parents=True)

out.mkdir(parents=True,exist_ok=True)
source_root=out/'source'
reset_directory(source_root)
with tarfile.open(archive,'r:xz') as tar:
    tar.extractall(source_root,filter='data')
tree=source_root/'kwayland-6.3.6'
original_files={str(p.relative_to(tree)):hashlib.sha256(p.read_bytes()).hexdigest()
                for p in tree.rglob('*') if p.is_file()}
for relative,record in metadata['changed_sources'].items():
    if original_files.get(relative)!=record['upstream_sha256']:
        raise SystemExit(f'Unexpected upstream source: {relative}')
for record in metadata['patches']:
    patch=root/record['path']
    if hashlib.sha256(patch.read_bytes()).hexdigest()!=record['sha256']:
        raise SystemExit(f'Patch identity mismatch: {patch}')
    subprocess.run(['patch','--batch','--fuzz=0','-p1','-i',str(patch)],cwd=tree,check=True)
patched_files={str(p.relative_to(tree)):hashlib.sha256(p.read_bytes()).hexdigest()
               for p in tree.rglob('*') if p.is_file()}
expected=dict(original_files)
expected.update({path:item['patched_sha256'] for path,item in metadata['changed_sources'].items()})
if patched_files!=expected:
    raise SystemExit('Patched source tree differs from the exact recorded change')
(out/'source-tree.json').write_text(json.dumps(patched_files,sort_keys=True,indent=2)+'\n')
licenses=out/'LICENSES'
reset_directory(licenses)
shutil.copytree(tree/'LICENSES',licenses,dirs_exist_ok=True)

# Merge directories only. Ordinary files point to read-only source inputs;
# guest absolute symlinks are rooted inside the isolated target view.
target=out/'target'
reset_directory(target)
for base in (root/'build/desktop/sysroot',root/'build/kwayland-host-tools/target-dev'):
    if not base.is_dir(): raise SystemExit(f'Missing target input: {base}')
    for directory,dirs,files in os.walk(base,followlinks=False):
        relative=Path(directory).relative_to(base)
        destination=target/relative
        if destination.is_symlink(): destination.unlink()
        destination.mkdir(parents=True,exist_ok=True)
        for name in list(dirs):
            if (Path(directory)/name).is_symlink():
                dirs.remove(name)
                files.append(name)
        for name in files:
            original=Path(directory)/name
            merged=destination/name
            if merged.is_symlink() or merged.is_file(): merged.unlink()
            if merged.exists(): raise SystemExit(f'Target overlay type conflict: {merged}')
            if original.is_symlink():
                link=os.readlink(original)
                if link.startswith('/'):
                    link=os.path.relpath(target/link.lstrip('/'),merged.parent)
                merged.symlink_to(link)
            else:
                merged.symlink_to(original)

cxx_versions=list((target/'usr/include/c++').iterdir())
if len(cxx_versions)!=1: raise SystemExit('Expected one pinned libstdc++ header version')
cxx_headers=cxx_versions[0]
cxx_target=cxx_headers/'aarch64-alpine-linux-musl'
if not cxx_target.is_dir(): raise SystemExit('Missing AArch64 libstdc++ headers')
clang=Path(os.environ['CLANG']).resolve()
if not clang.is_file(): raise SystemExit('CLANG must name an executable compiler')
builtins=root/'build/upstream/builtins/libclang_rt.builtins-aarch64.a'
if not builtins.is_file(): raise SystemExit('Missing target Clang builtins archive')
config={'clang':str(clang),'target':str(target),'cxx_headers':str(cxx_headers),
        'cxx_target':str(cxx_target),'builtins':str(builtins)}
(out/'compiler.json').write_text(json.dumps(config,indent=2)+'\n')
driver='''#!/usr/bin/env python3
from pathlib import Path
import json,os,sys
config=json.loads(Path(__file__).with_name("compiler.json").read_text())
args=sys.argv[1:]
cxx=Path(__file__).name.endswith("cxx")
target=config["target"]
command=[config["clang"],"--target=aarch64-linux-musl","--sysroot="+target,
         "-mcpu=cortex-a53","-mno-outline-atomics","-fuse-ld=lld","-nostdlib"]
if cxx:
    command += ["-nostdinc++","-isystem",config["cxx_headers"],"-isystem",config["cxx_target"]]
query=any(a in ("--version","-dumpmachine","-dumpversion") or a.startswith("-print") for a in args)
compile_only=query or any(a in ("-c","-E","-S","-fsyntax-only") for a in args)
if compile_only:
    command+=args
else:
    shared="-shared" in args
    command += ["-Wl,--as-needed"]
    if not shared:
        command += ["-pie",target+"/usr/lib/Scrt1.o",
                    "-Wl,--dynamic-linker,/lib/ld-musl-aarch64.so.1"]
    command += [target+"/usr/lib/crti.o"]+args
    command += ["-L"+target+"/usr/lib","-L"+target+"/lib"]
    if cxx: command += ["-lstdc++"]
    command += ["-l:libgcc_s.so.1","-lm","-lc",config["builtins"],
                target+"/usr/lib/crtn.o","-Wl,-z,defs","-Wl,-z,max-page-size=4096",
                "-Wl,-z,relro","-Wl,-z,now","-Wl,--build-id=none",
                "-Wl,-rpath-link,"+target+"/usr/lib:"+target+"/lib"]
os.execv(command[0],command)
'''
for name in ('cross-cc','cross-cxx'):
    path=out/name
    path.write_text(driver)
    path.chmod(0o755)
toolchain=f'''set(CMAKE_SYSTEM_NAME Linux)
set(CMAKE_SYSTEM_PROCESSOR aarch64)
set(CMAKE_C_COMPILER "{out}/cross-cc")
set(CMAKE_CXX_COMPILER "{out}/cross-cxx")
set(CMAKE_AR "{clang.parent}/llvm-ar")
set(CMAKE_RANLIB "{clang.parent}/llvm-ranlib")
set(CMAKE_SYSROOT "{target}")
set(CMAKE_FIND_ROOT_PATH "{target}")
set(CMAKE_FIND_ROOT_PATH_MODE_PROGRAM NEVER)
set(CMAKE_FIND_ROOT_PATH_MODE_LIBRARY ONLY)
set(CMAKE_FIND_ROOT_PATH_MODE_INCLUDE ONLY)
set(CMAKE_FIND_ROOT_PATH_MODE_PACKAGE ONLY)
set(CMAKE_TRY_COMPILE_TARGET_TYPE STATIC_LIBRARY)
'''
(out/'toolchain.cmake').write_text(toolchain)
reset_directory(out/'cmake-build')
PY

export PATH="$kw_tools/bin:$PATH"
export PKG_CONFIG_SYSROOT_DIR="$kw_out/target"
export PKG_CONFIG_LIBDIR="$kw_out/target/usr/lib/pkgconfig:$kw_out/target/usr/share/pkgconfig"
export PKG_CONFIG_PATH=""
"$kw_tools/bin/cmake" \
    -S "$kw_out/source/kwayland-6.3.6" -B "$kw_out/cmake-build" -G Ninja \
    -DCMAKE_TOOLCHAIN_FILE="$kw_out/toolchain.cmake" \
    -DCMAKE_MAKE_PROGRAM="$kw_tools/bin/ninja" \
    -DCMAKE_BUILD_TYPE=MinSizeRel -DCMAKE_INSTALL_PREFIX=/usr \
    -DCMAKE_INSTALL_LIBDIR=lib -DCMAKE_SKIP_RPATH=ON \
    -DCMAKE_EXPORT_COMPILE_COMMANDS=ON -DBUILD_SHARED_LIBS=ON \
    -DBUILD_TESTING=OFF -DBUILD_QCH=OFF \
    -DQT_HOST_PATH="$kw_tools/host/usr" \
    -DECM_DIR="$kw_tools/host/usr/share/ECM/cmake" \
    -DQt6_DIR="$kw_out/target/usr/lib/cmake/Qt6" \
    -DPKG_CONFIG_EXECUTABLE=/usr/bin/pkg-config \
    -DWaylandScanner_EXECUTABLE="$kw_root/build/wayland/wayland-scanner" \
    -DWaylandProtocols_DATADIR="$kw_out/target/usr/share/wayland-protocols"
"$kw_tools/bin/cmake" --build "$kw_out/cmake-build" \
    --target KWaylandClient --parallel "${KAMOME_BUILD_JOBS:-4}"

python3 - <<'PY'
from pathlib import Path
import hashlib,json,re,shutil,subprocess

root=Path.cwd()
out=root/'build/kwayland'
target=out/'target'
metadata=json.loads((root/'ThirdParty/kwayland/SOURCES.json').read_text())
built=out/'cmake-build/bin/libKWaylandClient.so.6.3.6'
if not built.is_file():
    candidates=list((out/'cmake-build').rglob('libKWaylandClient.so.6.3.6'))
    if len(candidates)!=1: raise SystemExit('Expected exactly one built KWayland DSO')
    built=candidates[0]

def readelf(path,*args):
    return subprocess.run(['readelf',*args,str(path)],text=True,capture_output=True,check=True).stdout

def symbols(path):
    result={}
    for line in readelf(path,'--dyn-syms','--wide').splitlines():
        parts=line.split()
        if (len(parts)>7 and parts[0].endswith(':') and parts[6]!='UND'
                and parts[4] in ('GLOBAL','WEAK') and parts[5] in ('DEFAULT','PROTECTED')):
            result[parts[7]]={'type':parts[3],'binding':parts[4],'bytes':int(parts[2])}
    return result

dynamic=readelf(built,'-d')
header=readelf(built,'-h')
if 'AArch64' not in header or not re.search(r'Type:\s+DYN',header):
    raise SystemExit('Built KWayland is not an AArch64 shared ELF')
sonames=re.findall(r'\(SONAME\).*\[([^\]]+)\]',dynamic)
if sonames!=[metadata['soname']]: raise SystemExit(f'Wrong KWayland SONAME: {sonames}')
if '(RPATH)' in dynamic or '(RUNPATH)' in dynamic:
    raise SystemExit('Built KWayland must have no runtime search path')
original=root/'build/desktop/sysroot'/metadata['guest_library'].lstrip('/')
before=symbols(original)
after=symbols(built)
missing=sorted(set(before)-set(after))
changed=sorted(name for name in set(before)&set(after)
               if before[name]['type']!=after[name]['type']
               or (before[name]['type']=='OBJECT' and before[name]['bytes']!=after[name]['bytes']))
abi={'original_sha256':hashlib.sha256(original.read_bytes()).hexdigest(),
     'original_export_count':len(before),'rebuilt_export_count':len(after),
     'missing_exports':missing,'changed_export_types_or_object_sizes':changed}
(out/'abi-check.json').write_text(json.dumps(abi,indent=2)+'\n')
if missing or changed:
    raise SystemExit('KWayland exported ABI mismatch; inspect build/kwayland/abi-check.json')

needed=re.findall(r'\(NEEDED\).*\[([^\]]+)\]',dynamic)
queue=list(needed)
closure={}
while queue:
    soname=queue.pop()
    if soname in closure: continue
    candidates=[target/'usr/lib'/soname,target/'lib'/soname]
    dependency=next((p for p in candidates if p.is_file()),None)
    if dependency is None: raise SystemExit(f'Unresolved target dependency: {soname}')
    if 'AArch64' not in readelf(dependency,'-h'):
        raise SystemExit(f'Non-AArch64 dependency: {soname}')
    dependency_bytes=dependency.read_bytes()
    closure[soname]={'sha256':hashlib.sha256(dependency_bytes).hexdigest(),'bytes':len(dependency_bytes)}
    queue+=re.findall(r'\(NEEDED\).*\[([^\]]+)\]',readelf(dependency,'-d'))

staged=out/'libKWaylandClient.so.6.3.6'
temporary=staged.with_suffix('.tmp')
shutil.copyfile(built,temporary)
temporary.chmod(0o755)
temporary.replace(staged)
inputs=['ThirdParty/kwayland/SOURCES.json','ThirdParty/kwayland/TOOLS.json',
        'scripts/build_kwayland.sh','scripts/prepare_kwayland_tools.py',
        metadata['source']['path'],'build/kwayland-host-tools/prepared.json',
        'ThirdParty/desktop/PACKAGES.json','build/wayland/wayland-scanner',
        'build/upstream/builtins/libclang_rt.builtins-aarch64.a',
        'build/kwayland/source-tree.json']
inputs += [item['path'] for item in metadata['patches']]
input_hashes={p:hashlib.sha256((root/p).read_bytes()).hexdigest() for p in inputs if (root/p).is_file()}
compiler=json.loads((out/'compiler.json').read_text())['clang']
compiler_identity={'version':subprocess.run([compiler,'--version'],text=True,capture_output=True,check=True).stdout,
                   'sha256':hashlib.sha256(Path(compiler).read_bytes()).hexdigest()}
payload=staged.read_bytes()
manifest={'schema':1,'purpose':'Real KWayland 6.3.6 with legacy pointer event frame compatibility',
          'guest_execution_passed':False,'upstream_version':'6.3.6',
          'soname':metadata['soname'],'rpath':None,'runpath':None,
          'dt_needed':needed,'target_dependency_closure':dict(sorted(closure.items())),
          'abi_check':abi,'compiler':compiler_identity,'source_and_build_inputs_sha256':input_hashes,
          'files':{metadata['guest_library']:{'path':str(staged.relative_to(root)),
                   'mode':0o755,'bytes':len(payload),'sha256':hashlib.sha256(payload).hexdigest()}}}
manifest_path=out/'manifest.json'
temporary_manifest=manifest_path.with_suffix('.tmp')
temporary_manifest.write_text(json.dumps(manifest,indent=2)+'\n')
temporary_manifest.replace(manifest_path)
print(f'Built and checked KWayland 6.3.6: {len(payload)} bytes, {len(after)} exports; actual guest acceptance remains required.')
PY
