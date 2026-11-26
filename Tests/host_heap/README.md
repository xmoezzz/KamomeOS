# Production heap fragmentation regression

This small host test compiles the kernel's actual `Sources/Heap.swift` allocator
against a 16 MiB aligned arena. Only architecture and console functions are
replaced; the allocator is not reimplemented.

From the project root, using a host Swift compiler on `PATH`:

```sh
Tests/host_heap/run.sh
```

To select a compiler explicitly:

```sh
SWIFTC=/absolute/path/to/swiftc Tests/host_heap/run.sh
```

The runner builds in a temporary directory and removes its executable afterward;
it does not change the kernel build. The test was verified with Swift 6.2.1 on
Linux and has imports for Linux and Darwin hosts.

The regression creates two separated free holes around live guard allocations.
It proves that a 100-byte allocation can correctly choose an earlier hole than
a preceding 129-byte allocation using the same alignment. The former boot
selftest incorrectly required these differently sized allocations to return
the same pointer; it failed despite unchanged free space and intact guard data.

The fixed boot selftest uses an identical 129-byte request when asserting exact
reuse, writes its complete payload, validates adjacent live data, and verifies
that both free-space accounting and block-chain count return to their baseline.

This host regression checks that selftests pass on clean and fragmented heaps,
that live guard bytes survive, and that releasing the guards coalesces the entire
arena enough to satisfy one allocation covering every available payload byte.

This verifies allocation logic and metadata/data preservation in a single-threaded
host process. It does not emulate timer interrupts, IRQ mask restoration, the
linker's physical arena placement or MMU mappings; boot and QEMU regressions cover
those integration boundaries.

Expected final line:

```text
PASS production heap regression: 11 assertions
```
