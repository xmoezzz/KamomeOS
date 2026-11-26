#!/usr/bin/env python3
"""Prepare pinned native Qt 6 tools and an isolated KWayland target-devel overlay.

This is a build-host dependency set, not a guest runtime or a full Alpine root.
Only DT_NEEDED dependencies of the selected native executables are resolved.
No APK installation script is run and the desktop sysroot is never modified.
"""
from __future__ import annotations

import argparse
import base64
import concurrent.futures
import hashlib
import io
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import tarfile
import urllib.request
import zlib

from fetch_desktop import extract

ROOT = Path(__file__).resolve().parent.parent
OUT = ROOT / "build/kwayland-host-tools"
CACHE = OUT / "cache"
LOCK = ROOT / "ThirdParty/kwayland/TOOLS.json"
BRANCH = "v3.22"
ORIGIN = "https://dl-cdn.alpinelinux.org/alpine"
SEEDS = {
    "x86_64": ("cmake", "ninja-build", "extra-cmake-modules", "qt6-qtbase-dev", "qt6-qtwayland-dev", "qt6-qtwayland"),
    "aarch64": ("qt6-qtbase-private-dev", "qt6-qtwayland-dev", "plasma-wayland-protocols"),
}


def digest(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def get(url: str) -> bytes:
    with urllib.request.urlopen(url, timeout=45) as response:
        return response.read()


def indexes() -> list[dict]:
    def read(pair: tuple[str, str]) -> dict:
        arch, repo = pair
        url = f"{ORIGIN}/{BRANCH}/{repo}/{arch}/APKINDEX.tar.gz"
        path = CACHE / f"{arch}-{repo}-APKINDEX.tar.gz"
        data = path.read_bytes() if path.exists() else get(url)
        path.write_bytes(data)
        with tarfile.open(fileobj=io.BytesIO(data), mode="r:gz") as archive:
            content = archive.extractfile("APKINDEX").read().decode()
        packages = []
        for block in content.split("\n\n"):
            fields = dict(line.split(":", 1) for line in block.splitlines() if ":" in line)
            if "P" in fields:
                packages.append(dict(fields, architecture=arch, repository=repo))
        return dict(url=url, sha256=digest(data), architecture=arch, repository=repo, packages=packages)

    with concurrent.futures.ThreadPoolExecutor(max_workers=4) as executor:
        return list(executor.map(read, ((a, r) for a in SEEDS for r in ("main", "community"))))


def record(row: dict) -> dict:
    arch, name, version = row["architecture"], row["P"], row["V"]
    origin = row.get("o", name)
    commit = row.get("c")
    return {
        "name": name, "version": version, "architecture": arch,
        "repository": row["repository"],
        "url": f"{ORIGIN}/{BRANCH}/{row['repository']}/{arch}/{name}-{version}.apk",
        "license": row.get("L"), "upstream": row.get("U"),
        "source_package": origin, "source_build_commit": commit,
        "source_recipe": f"https://gitlab.alpinelinux.org/alpine/aports/-/blob/{commit}/{row['repository']}/{origin}/APKBUILD" if commit else None,
        "apk_index_checksum": row["C"],
    }


def verify_apk(data: bytes, item: dict) -> dict:
    """Check the index's compressed control checksum and its signed data hash.

    Initial acquisition trusts the official HTTPS index; this is not a claim
    that an APK signing key is independently authenticated. Subsequent builds
    additionally require the complete archive's pinned SHA-256 and byte size.
    """
    remaining = data
    control = None
    payload_hash = None
    while remaining:
        stream = zlib.decompressobj(31)
        plain = stream.decompress(remaining) + stream.flush()
        if not stream.eof:
            raise ValueError("truncated APK gzip stream")
        compressed = remaining[:len(remaining) - len(stream.unused_data)]
        remaining = stream.unused_data
        with tarfile.open(fileobj=io.BytesIO(plain), mode="r:") as archive:
            names = archive.getnames()
            if ".PKGINFO" in names:
                if control is not None:
                    raise ValueError("duplicate APK control stream")
                checksum = "Q1" + base64.b64encode(hashlib.sha1(compressed).digest()).decode()
                if checksum != item["apk_index_checksum"]:
                    raise ValueError(f"APK index checksum mismatch: {item['name']}")
                text = archive.extractfile(".PKGINFO").read().decode()
                control = dict(line.split(" = ", 1) for line in text.splitlines() if " = " in line)
            elif not all(name.startswith(".SIGN.") for name in names):
                if payload_hash is not None:
                    raise ValueError("duplicate APK payload stream")
                payload_hash = digest(compressed)
    if control is None or payload_hash != control.get("datahash"):
        raise ValueError(f"APK payload identity mismatch: {item['name']}")
    for key, expected in (("pkgname", item["name"]), ("pkgver", item["version"])):
        if control.get(key) != expected:
            raise ValueError(f"APK metadata mismatch: {key}")
    if control.get("arch") not in (item["architecture"], "noarch"):
        raise ValueError("APK metadata mismatch: arch")
    return control


def acquire(item: dict, pin: bool) -> dict:
    path = CACHE / item["architecture"] / f"{item['name']}-{item['version']}.apk"
    path.parent.mkdir(parents=True, exist_ok=True)
    data = path.read_bytes() if path.exists() else get(item["url"])
    control = verify_apk(data, item)
    actual = digest(data)
    if not pin and (actual != item.get("sha256") or len(data) != item.get("bytes")):
        raise ValueError(f"pinned APK identity mismatch: {path.name}")
    if not path.exists():
        path.write_bytes(data)
    result = dict(item, sha256=actual, bytes=len(data), payload_architecture=control["arch"])
    destination = OUT / ("host" if item["architecture"] == "x86_64" else "target-dev")
    extract(path, destination)
    print(f"Prepared {item['architecture']} {item['name']} {item['version']}", flush=True)
    return result


def needed(path: Path) -> list[str]:
    result = subprocess.run(["readelf", "-d", str(path)], check=True, capture_output=True, text=True)
    return re.findall(r"\(NEEDED\).*\[([^\]]+)\]", result.stdout)


def native_tools() -> list[Path]:
    prefix = OUT / "host"
    paths = [prefix / "usr/bin/cmake", prefix / "usr/bin/ctest", prefix / "usr/bin/cpack", prefix / "usr/lib/ninja-build/bin/ninja"]
    paths += list((prefix / "usr/lib/qt6/libexec").glob("*"))
    paths += [prefix / "usr/lib/qt6/bin/qtpaths", prefix / "usr/lib/qt6/bin/qmake"]
    result = []
    for path in paths:
        if path.is_file() and not path.is_symlink():
            with path.open("rb") as source:
                if source.read(4) == b"\x7fELF":
                    result.append(path)
    return sorted(result)


def find_library(name: str) -> Path | None:
    for directory in (OUT / "host/lib", OUT / "host/usr/lib"):
        path = directory / name
        if path.is_file():
            return path.resolve()
    return None


def resolve() -> dict:
    data = indexes()
    rows = {(p["architecture"], p["P"]): p for index in data for p in index["packages"]}
    providers = {}
    for index in data:
        if index["architecture"] == "x86_64":
            for p in index["packages"]:
                for provided in p.get("p", "").split():
                    if provided.startswith("so:"):
                        providers.setdefault(provided.split("=", 1)[0][3:], p)
    selected = {}
    for arch, names in SEEDS.items():
        for name in names:
            row = rows[arch, name]
            if name.startswith("qt6-") and row["V"].split("-r")[0] != "6.8.3":
                raise ValueError("KWayland build requires the pinned Qt 6.8.3 release")
            selected[arch, name] = acquire(record(row), True)
    queue = native_tools()
    inspected = set()
    while queue:
        path = queue.pop()
        if path in inspected:
            continue
        inspected.add(path)
        for soname in needed(path):
            library = find_library(soname)
            if library is None:
                row = providers.get(soname)
                if row is None:
                    raise ValueError(f"no pinned provider for native library {soname}")
                key = ("x86_64", row["P"])
                if key in selected:
                    raise ValueError(f"installed provider lacks native library {soname}")
                selected[key] = acquire(record(row), True)
                queue.extend(native_tools())
                library = find_library(soname)
                if library is None:
                    raise ValueError(f"provider did not install native library {soname}")
            queue.append(library)
    return {
        "schema": 1, "purpose": "Native Qt6.8.3 build tools and isolated AArch64 KWayland development overlay",
        "branch": BRANCH, "host_architecture": "x86_64", "target_architecture": "aarch64",
        "resolution": "Chosen executable DT_NEEDED closure, not the development packages' complete dependency trees",
        "verification": "Official HTTPS index checksum, control datahash, pinned full APK SHA256 and size; no install scripts",
        "indexes": [{k: v for k, v in index.items() if k != "packages"} for index in data],
        "packages": sorted(selected.values(), key=lambda p: (p["architecture"], p["name"])),
    }


def wrappers() -> dict:
    prefix = OUT / "host"
    bin_directory = OUT / "bin"
    bin_directory.mkdir(parents=True, exist_ok=True)
    loader = prefix / "lib/ld-musl-x86_64.so.1"
    if not loader.is_file():
        raise ValueError("missing native musl loader")
    identities = {}
    for path in native_tools():
        original = path.with_name(path.name + ".kamome-elf")
        path.rename(original)
        relative = os.path.relpath(prefix, path.parent)
        script = "#!/bin/sh\nset -eu\n" + \
            'kamome_tools_path="$(readlink -f -- "$0")"\n' + \
            f'kamome_tools_prefix="$(CDPATH= cd -- "$(dirname -- "$kamome_tools_path")/{relative}" && pwd)"\n' + \
            'export CMAKE_ROOT="$kamome_tools_prefix/usr/share/cmake"\n' + \
            f'exec "$kamome_tools_prefix/lib/ld-musl-x86_64.so.1" --library-path "$kamome_tools_prefix/lib:$kamome_tools_prefix/usr/lib" "$kamome_tools_prefix/{original.relative_to(prefix)}" "$@"\n'
        path.write_text(script)
        path.chmod(0o755)
        name = "ninja" if path.name == "ninja-build" else path.name
        link = bin_directory / name
        if link.exists() or link.is_symlink():
            link.unlink()
        link.symlink_to(os.path.relpath(path, bin_directory))
        identities[name] = {"path": str(path.relative_to(ROOT)), "elf_sha256": digest(original.read_bytes()), "wrapper_sha256": digest(path.read_bytes())}
    scanner = ROOT / "build/wayland/wayland-scanner"
    if scanner.is_file():
        link = bin_directory / "wayland-scanner"
        if link.exists() or link.is_symlink():
            link.unlink()
        link.symlink_to(os.path.relpath(scanner, bin_directory))
        identities["wayland-scanner"] = {"path": str(scanner.relative_to(ROOT)), "sha256": digest(scanner.read_bytes())}
    environment = {
        "QT_HOST_PATH": str(prefix / "usr"),
        "ECM_DIR": str(prefix / "usr/share/ECM/cmake"),
        "CMAKE_COMMAND": str(bin_directory / "cmake"),
        "CMAKE_MAKE_PROGRAM": str(bin_directory / "ninja"),
        "target_development_overlay": str(OUT / "target-dev"),
    }
    (OUT / "prepared.json").write_text(json.dumps({"schema": 1, "lock_sha256": digest(LOCK.read_bytes()), "environment": environment, "executables": identities}, indent=2) + "\n")
    return environment


def check_tools() -> dict:
    """Exercise imported Qt tools and a CMake-generated Ninja command."""
    native_bin = OUT / "bin"
    versions = {}
    for name, argument in (("moc", "-v"), ("rcc", "-v"), ("uic", "-v"), ("ninja", "--version"), ("cmake", "--version")):
        completed = subprocess.run([str(native_bin / name), argument], check=True, capture_output=True, text=True)
        output = (completed.stdout + completed.stderr).strip()
        versions[name] = output.splitlines()[0]
        print(output, flush=True)
    probe = OUT / "probe"
    probe.mkdir(exist_ok=True)
    if (probe / "build").exists():
        shutil.rmtree(probe / "build")
    (probe / "Probe.h").write_text(
        '#include <QObject>\nclass KamomeToolProbe : public QObject {\n'
        '    Q_OBJECT\npublic: using QObject::QObject;\nsignals: void changed(int value);\n};\n')
    (probe / "CMakeLists.txt").write_text('''cmake_minimum_required(VERSION 3.16)
project(KamomeNativeQtTools LANGUAGES CXX)
find_package(Qt6 6.8.3 EXACT CONFIG REQUIRED COMPONENTS CoreTools)
add_custom_command(OUTPUT "${CMAKE_CURRENT_BINARY_DIR}/moc_Probe.cpp"
    COMMAND "${CMAKE_COMMAND}" -E echo "Checking actual imported Qt6::moc"
    COMMAND Qt6::moc "${CMAKE_CURRENT_SOURCE_DIR}/Probe.h" -o "${CMAKE_CURRENT_BINARY_DIR}/moc_Probe.cpp"
    DEPENDS "${CMAKE_CURRENT_SOURCE_DIR}/Probe.h" VERBATIM)
add_custom_target(probe ALL DEPENDS "${CMAKE_CURRENT_BINARY_DIR}/moc_Probe.cpp")
''')
    subprocess.run([str(native_bin / "cmake"), "-S", str(probe), "-B", str(probe / "build"), "-G", "Ninja",
                    f"-DCMAKE_MAKE_PROGRAM={native_bin / 'ninja'}", f"-DCMAKE_PREFIX_PATH={OUT / 'host/usr'}"], check=True)
    subprocess.run([str(native_bin / "cmake"), "--build", str(probe / "build")], check=True)
    generated = (probe / "build/moc_Probe.cpp").read_text()
    if "KamomeToolProbe::staticMetaObject" not in generated or "changed" not in generated:
        raise ValueError("native Qt meta-object generation did not produce the actual probe class")
    print("PASS native CMake/Ninja/imported Qt6::moc code generation", flush=True)
    return {"versions": versions, "cmake_ninja_imported_moc_passed": True,
            "generated_probe_sha256": digest(generated.encode())}


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--resolve", action="store_true", help="Explicitly refresh the pinned package lock from official Alpine indexes")
    args = parser.parse_args()
    CACHE.mkdir(parents=True, exist_ok=True)
    for name in ("host", "target-dev", "bin"):
        path = OUT / name
        if path.is_symlink():
            raise ValueError(f"refusing symlink output root: {path}")
        if path.exists():
            shutil.rmtree(path)
        path.mkdir()
    if args.resolve:
        lock = resolve()
        LOCK.parent.mkdir(parents=True, exist_ok=True)
        LOCK.write_text(json.dumps(lock, indent=2) + "\n")
    else:
        lock = json.loads(LOCK.read_text())
        if lock.get("schema") != 1 or lock.get("branch") != BRANCH:
            raise ValueError("unsupported host tools lock")
        for item in lock["packages"]:
            acquire(item, False)
    print(json.dumps(wrappers(), indent=2))
    validation = check_tools()
    prepared_path = OUT / "prepared.json"
    prepared = json.loads(prepared_path.read_text())
    prepared["validation"] = validation
    prepared_path.write_text(json.dumps(prepared, indent=2) + "\n")


if __name__ == "__main__":
    main()
