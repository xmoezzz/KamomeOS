# KSharedDataCache regression headers

`HEADERS.json` pins the official Alpine AArch64 `kcoreaddons-dev` 6.13.0-r0
archive by URL, byte count and SHA-256. The package supplies the matching
public `KSharedDataCache` and generated export headers; package scripts are
never executed. Downloaded APKs use the existing desktop download-cache
directory and are not required in a release ZIP.

After preparing the ordinary pinned desktop sysroot and target Clang builtins,
build the isolated regression with:

```sh
CLANG=/absolute/path/to/clang bash scripts/build_cache_probe.sh
```

Add `build/cache-probe/manifest.json` to the runtime archive's extra manifests.
The real guest executable supports `--file` and `--anonymous`. Both modes use
the unmodified upstream KSharedDataCache implementation. The second mode gives
only that test process an unavailable cache directory under procfs, exercising
the library's actual anonymous-mapping fallback. It does not change Plasma's
environment. A successful compile is not runtime acceptance.

The development header's upstream SPDX license is LGPL-2.0-only; the pinned
Alpine package records its aggregate licenses and source recipe in the lock.
These headers are build inputs, not an additional replacement implementation.
