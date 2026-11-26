#!/usr/bin/env python3
"""Replace one regular file in an existing Kamome runtime archive.

This is intended for release-to-release changes that only modify a project-owned
file while the pinned distribution sysroot is not present. The archive is fully
rewritten and its provenance manifest is updated; no guest bytes are silently
patched in place.
"""
from __future__ import annotations
import argparse, hashlib, json, struct
from pathlib import Path

MAGIC=b"KAMOMEAR"
HEADER=struct.Struct("<8sIIQII")
RECORD=struct.Struct("<IIIIQQ")

def sha256_file(path: Path) -> str:
    h=hashlib.sha256()
    with path.open('rb') as f:
        for chunk in iter(lambda:f.read(8*1024*1024), b''):
            h.update(chunk)
    return h.hexdigest()

def main() -> int:
    ap=argparse.ArgumentParser()
    ap.add_argument('archive',type=Path)
    ap.add_argument('guest_path')
    ap.add_argument('source',type=Path)
    ap.add_argument('--manifest',type=Path)
    args=ap.parse_args()
    replacement=args.source.read_bytes()
    src=args.archive
    tmp=src.with_suffix(src.suffix+'.tmp')
    found=0
    entries=0
    with src.open('rb') as inp, tmp.open('wb+') as out:
        head=HEADER.unpack(inp.read(HEADER.size))
        magic,version,hsize,old_end,count,reserved=head
        if magic!=MAGIC or version!=1 or hsize!=HEADER.size:
            raise SystemExit('unsupported archive header')
        out.write(bytes(HEADER.size))
        while entries<count:
            base=inp.tell()
            raw=inp.read(RECORD.size)
            if len(raw)!=RECORD.size: raise SystemExit('truncated archive record')
            kind,mode,plen,rsv,dlen,span=RECORD.unpack(raw)
            path_bytes=inp.read(plen)
            path=path_bytes.decode()
            data_offset=(RECORD.size+plen+15)&~15
            inp.seek(base+data_offset)
            data=inp.read(dlen)
            if len(data)!=dlen: raise SystemExit('truncated archive data')
            if path==args.guest_path:
                if kind!=1: raise SystemExit('target is not a regular file')
                data=replacement; dlen=len(data); found+=1
            new_data_offset=data_offset
            new_span=(new_data_offset+dlen+15)&~15
            out.write(RECORD.pack(kind,mode,plen,rsv,dlen,new_span))
            out.write(path_bytes)
            out.write(bytes(new_data_offset-RECORD.size-plen))
            out.write(data)
            out.write(bytes(new_span-new_data_offset-dlen))
            inp.seek(base+span)
            entries+=1
        if found!=1: raise SystemExit(f'expected exactly one target, found {found}')
        end=out.tell()
        out.seek(0)
        out.write(HEADER.pack(MAGIC,version,HEADER.size,end,count,reserved))
    tmp.replace(src)

    manifest=args.manifest or src.parent/'archive-manifest.json'
    if manifest.exists():
        doc=json.loads(manifest.read_text())
        updated=False
        for item in doc.get('files',[]):
            if item.get('path')==args.guest_path:
                item['bytes']=len(replacement)
                item['sha256']=hashlib.sha256(replacement).hexdigest()
                try: item['source']=str(args.source.resolve().relative_to(Path.cwd().resolve()))
                except ValueError: item['source']=str(args.source)
                updated=True
                break
        if not updated: raise SystemExit('archive manifest does not contain target')
        doc['bytes']=src.stat().st_size
        doc['sha256']=sha256_file(src)
        doc['guest_execution_passed']=False
        doc['note']='Archive updated from an already verified runtime; guest execution must be revalidated.'
        manifest.write_text(json.dumps(doc,indent=2)+'\n')
    print(json.dumps({'archive':str(src),'bytes':src.stat().st_size,'sha256':sha256_file(src),
                      'guest_path':args.guest_path,'source':str(args.source)},indent=2))
    return 0
if __name__=='__main__': raise SystemExit(main())
