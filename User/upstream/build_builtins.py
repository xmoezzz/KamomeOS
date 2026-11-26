#!/usr/bin/env python3
"""Build the pinned upstream compiler-rt generic/AArch64 FP builtin profile."""
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
import argparse
import re
import subprocess

p=argparse.ArgumentParser()
p.add_argument('--clang',required=True)
p.add_argument('--ar',required=True)
p.add_argument('--source',type=Path,required=True)
p.add_argument('--sysroot',type=Path,required=True)
p.add_argument('--output',type=Path,required=True)
p.add_argument('--jobs',type=int,default=4)
a=p.parse_args()
source=a.source.resolve()/'lib/builtins'
cmake=(source/'CMakeLists.txt').read_text()
names=[]
for group in ('GENERIC_SOURCES','GENERIC_TF_SOURCES'):
    body=re.search(r'set\('+group+r'\s+(.*?)\n\)',cmake,re.S)
    if body is None:raise SystemExit(f'missing upstream group {group}')
    names.extend(re.findall(r'^\s*([A-Za-z0-9_./]+\.c)\s*$',body.group(1),re.M))
names.remove('fp_mode.c')
names.append('aarch64/fp_mode.c')
a.output.mkdir(parents=True,exist_ok=True)
flags=['--target=aarch64-linux-musl','--sysroot='+str(a.sysroot.resolve()),
       '-mcpu=cortex-a53','-mno-outline-atomics','-ffreestanding','-fno-builtin',
       '-fno-stack-protector','-fno-pie','-fvisibility=hidden',
       '-ffunction-sections','-fdata-sections','-Os','-I'+str(source)]
def compile_one(name):
    obj=a.output/(name.replace('/','_')[:-2]+'.o')
    subprocess.run([a.clang,*flags,'-c',str(source/name),'-o',str(obj)],check=True)
    return obj
with ThreadPoolExecutor(max_workers=a.jobs) as pool:objects=list(pool.map(compile_one,names))
archive=a.output/'libclang_rt.builtins-aarch64.a'
subprocess.run([a.ar,'rcs',str(archive),*[str(o) for o in objects]],check=True)
(a.output/'sources.txt').write_text('\n'.join(names)+'\n')
print(f'compiler-rt: {len(objects)} upstream objects -> {archive}')
