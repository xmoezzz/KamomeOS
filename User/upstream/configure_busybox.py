#!/usr/bin/env python3
"""Apply a small explicit profile to upstream BusyBox allnoconfig output."""
from pathlib import Path
import sys

config=Path(sys.argv[1]);options=Path(sys.argv[2])
updates={}
for line in options.read_text().splitlines():
    if line.startswith('CONFIG_'):
        key,value=line.split('=',1);updates[key]=value
seen=set();lines=[]
for line in config.read_text().splitlines():
    key=line[2:-11] if line.startswith('# CONFIG_') and line.endswith(' is not set') else line.split('=',1)[0]
    if key in updates:line=key+'='+updates[key];seen.add(key)
    lines.append(line)
missing=set(updates)-seen
if missing:raise SystemExit('unknown BusyBox options: '+', '.join(sorted(missing)))
config.write_text('\n'.join(lines)+'\n')
