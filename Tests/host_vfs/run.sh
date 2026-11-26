#!/usr/bin/env bash
set -euo pipefail

# Parse the whole driver before a long compile. The working copy of this file
# may gain a source-list entry while an immutable snapshot is being compiled.
run_vfs_suite() {

test_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
project_dir=$(CDPATH= cd -- "$test_dir/../.." && pwd)
vfs_test_temp=$(mktemp -d "${TMPDIR:-/tmp}/kamome-vfs.XXXXXX")
trap 'rm -rf -- "$vfs_test_temp"' EXIT
swift_compiler=${SWIFTC:-swiftc}

# Native checks use an immutable source snapshot while agents edit independent
# kernel components; Swift diagnoses changing input files during compilation.
cp -R "$project_dir/Sources" "$vfs_test_temp/Sources"
cp -R "$test_dir" "$vfs_test_temp/tests"
project_dir="$vfs_test_temp"
test_dir="$vfs_test_temp/tests"

# Compile the actual loader and signal-trampoline preparation without the
# scheduler/syscall half of Process.swift. No loader implementation is copied
# into a test shim; changed source boundaries cause extraction to fail loudly.
python3 - "$project_dir" <<'PY'
from pathlib import Path
import sys
root = Path(sys.argv[1])
process = (root / 'Sources/Process.swift').read_text()
loader, boundary, _ = process.partition('\nenum PendingSyscall:')
assert boundary and 'enum ELFLoader {' in loader
signals = (root / 'Sources/Signals.swift').read_text()
start = signals.index('    static func prepareImage(root: UInt64) -> Bool {')
end = signals.index('\n    static func discard(', start)
(root / 'ELFLoader.swift').write_text(loader + '\nextension Signals {\n' + signals[start:end] + '\n}\n')
PY

"$swift_compiler" -O \
    "$project_dir/ELFLoader.swift" \
    "$project_dir/Sources/BootArchive.swift" \
    "$project_dir/Sources/BootConfiguration.swift" \
    "$project_dir/Sources/POSIXVFS.swift" \
    "$project_dir/Sources/RecordLocks.swift" \
    "$project_dir/Sources/DescriptorSets.swift" \
    "$project_dir/Sources/FileSystems.swift" \
    "$project_dir/Sources/ExecutableFiles.swift" \
    "$project_dir/Sources/VFSDevices.swift" \
    "$project_dir/Sources/VirtioGPU.swift" \
    "$project_dir/Sources/VirtioInput.swift" \
    "$project_dir/Sources/GraphicsDevices.swift" \
    "$project_dir/Sources/PTYLine.swift" \
    "$project_dir/Sources/DevPTS.swift" \
    "$project_dir/Sources/SymbolicLinks.swift" \
    "$project_dir/Sources/Mounts.swift" \
    "$project_dir/Sources/Credentials.swift" \
    "$project_dir/Sources/CredentialsSyscalls.swift" \
    "$project_dir/Sources/CredentialsVFS.swift" \
    "$project_dir/Sources/ProcFiles.swift" \
    "$project_dir/Sources/Namespaces.swift" \
    "$project_dir/Sources/NetworkNamespaces.swift" \
    "$project_dir/Sources/IPCNamespaces.swift" \
    "$project_dir/Sources/MessageQueues.swift" \
    "$project_dir/Sources/MQueueVFS.swift" \
    "$project_dir/Sources/NamespaceFiles.swift" \
    "$project_dir/Sources/ProcVFS.swift" \
    "$project_dir/Sources/ProcFD.swift" \
    "$project_dir/Sources/ProcControls.swift" \
    "$project_dir/Sources/Cgroups.swift" \
    "$project_dir/Sources/CgroupVFS.swift" \
    "$project_dir/Sources/VirtualMemory.swift" \
    "$project_dir/Sources/Futexes.swift" \
    "$project_dir/Sources/MemoryPressure.swift" \
    "$project_dir/Sources/MemoryFiles.swift" \
    "$project_dir/Sources/RegularMappings.swift" \
    "$project_dir/Sources/TimerFD.swift" \
    "$project_dir/Sources/UnixSockets.swift" \
    "$project_dir/Sources/InternetSockets.swift" \
    "$project_dir/Sources/Netlink.swift" \
    "$project_dir/Sources/LoopbackNetlink.swift" \
    "$project_dir/Sources/EventQueue.swift" \
    "$project_dir/Sources/TTY.swift" \
    "$project_dir/Sources/Entropy.swift" \
    "$test_dir/Shim.swift" \
    "$test_dir/ProcShim.swift" \
    "$test_dir/VMShim.swift" \
    "$test_dir/TTYTests.swift" \
    "$test_dir/IPCTests.swift" \
    "$test_dir/InternetTests.swift" \
    "$test_dir/MemoryTests.swift" \
    "$test_dir/MemoryLayoutTests.swift" \
    "$test_dir/LinuxMemoryTests.swift" \
    "$test_dir/RegularMemoryTests.swift" \
    "$test_dir/MRemapTests.swift" \
    "$test_dir/CredentialTests.swift" \
    "$test_dir/DeviceTests.swift" \
    "$test_dir/MountTests.swift" \
    "$test_dir/DevPTSMountTests.swift" \
    "$test_dir/CgroupTests.swift" \
    "$test_dir/ProcTests.swift" \
    "$test_dir/ProcRootTests.swift" \
    "$test_dir/ProcFDTests.swift" \
    "$test_dir/NamespaceFileTests.swift" \
    "$test_dir/MQueueTests.swift" \
    "$test_dir/ExecutableFileTests.swift" \
    "$test_dir/ELFLoaderTests.swift" \
    "$test_dir/FixedMappingTests.swift" \
    "$test_dir/BorrowedFileTests.swift" \
    "$test_dir/FallocateTests.swift" \
    "$test_dir/FutexTests.swift" \
    "$test_dir/SeqpacketTests.swift" \
    "$test_dir/SCMRightsBatchTests.swift" \
    "$test_dir/DescriptorProfileTests.swift" \
    "$test_dir/DevPTSTests.swift" \
    "$test_dir/EpollObjectTests.swift" \
    "$test_dir/RefreshLifetimeTests.swift" \
    "$test_dir/EmptyQueueTests.swift" \
    "$test_dir/ResizeMappingTests.swift" \
    "$test_dir/VisitMappingsTests.swift" \
    "$test_dir/FilesystemSharingTests.swift" \
    "$test_dir/main.swift" \
    -o "$vfs_test_temp/vfs-tests"
"$vfs_test_temp/vfs-tests"
"$vfs_test_temp/vfs-tests" --desktop-memory
}
{ run_vfs_suite "$@"; exit "$?"; }
