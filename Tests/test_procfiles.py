#!/usr/bin/env python3
"""Compile and exercise the actual ProcFiles formatter with mutable host fixtures."""
from pathlib import Path
import os
import shutil
import subprocess

root = Path(__file__).resolve().parent.parent
default = root.parent / 'toolchains/swift-6.2.1-RELEASE-ubuntu24.04/usr/bin/swiftc'
compiler = os.environ.get('SWIFTC') or (str(default) if default.is_file() else shutil.which('swiftc'))
if not compiler:
    raise SystemExit('Swift compiler missing; set SWIFTC')
output = root / 'build/procfiles-host-tests'
output.parent.mkdir(parents=True, exist_ok=True)
subprocess.run([compiler, '-O', str(root / 'Sources/ProcFiles.swift'), str(root / 'Sources/Credentials.swift'),
    str(root / 'Sources/SystemInfo.swift'),
    str(root / 'Sources/Namespaces.swift'),
    str(root / 'Sources/NetworkNamespaces.swift'),
    str(root / 'Sources/IPCNamespaces.swift'),
    str(root / 'Tests/procfiles/main.swift'), '-o', str(output)], check=True)
subprocess.run([str(output)], check=True)
