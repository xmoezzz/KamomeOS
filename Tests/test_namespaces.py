#!/usr/bin/env python3
"""Native checks of the actual kernel PID/UTS namespace core."""
from pathlib import Path
import os
import shutil
import subprocess

root = Path(__file__).resolve().parent.parent
default = root.parent / 'toolchains/swift-6.2.1-RELEASE-ubuntu24.04/usr/bin/swiftc'
compiler = os.environ.get('SWIFTC') or (str(default) if default.is_file() else shutil.which('swiftc'))
if not compiler:
    raise SystemExit('Swift compiler missing; set SWIFTC')
output = root / 'build/namespaces-host-tests'
output.parent.mkdir(parents=True, exist_ok=True)
subprocess.run([compiler, '-O', str(root / 'Sources/Namespaces.swift'), str(root / 'Sources/NetworkNamespaces.swift'),
    str(root / 'Sources/IPCNamespaces.swift'),
    str(root / 'Tests/namespaces/main.swift'), '-o', str(output)], check=True)
subprocess.run([str(output)], check=True)
