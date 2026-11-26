#!/usr/bin/env python3
"""Fetch a pinned AArch64 musl desktop sysroot without running package scripts.

The normal path consumes ThirdParty/desktop/PACKAGES.json and checks every
archive's SHA-256. --resolve deliberately creates that lock from the official
Alpine branch indexes. Extracted binaries are inputs, not proof of compatibility
with Kamome: actual guest execution is required separately.
"""
from __future__ import annotations

import argparse
import concurrent.futures
import hashlib
import io
import json
import os
from pathlib import Path, PurePosixPath
import re
import tarfile
import urllib.request

ROOT = Path(__file__).resolve().parent.parent
THIRD_PARTY = ROOT / "ThirdParty/desktop"
BUILD = ROOT / "build/desktop"
ORIGIN = "https://dl-cdn.alpinelinux.org/alpine"


def fetch(url: str) -> bytes:
    with urllib.request.urlopen(url, timeout=30) as response:
        return response.read()


def sha256(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def unversioned(value: str) -> str:
    return re.split(r"[<>=~]", value, maxsplit=1)[0]


def resolve(branch: str, requested: list[str]) -> dict:
    packages: dict[str, dict] = {}
    ambiguous: set[str] = set()
    indexes = []
    providers: dict[str, list[str]] = {}
    for repository in ("main", "community"):
        url = f"{ORIGIN}/{branch}/{repository}/aarch64/APKINDEX.tar.gz"
        data = fetch(url)
        indexes.append({"url": url, "sha256": sha256(data)})
        with tarfile.open(fileobj=io.BytesIO(data), mode="r:gz", ignore_zeros=True) as archive:
            source = archive.extractfile("APKINDEX")
            if source is None:
                raise ValueError("index has no APKINDEX member")
            index = source.read().decode()
        for paragraph in index.split("\n\n"):
            item = {line[0]: line[2:] for line in paragraph.splitlines()
                    if len(line) >= 2 and line[1] == ":"}
            if "P" not in item:
                continue
            name = item["P"]
            if name in packages:
                if item.get("C") != packages[name].get("C"):
                    ambiguous.add(name)
                continue
            item["repository"] = repository
            packages[name] = item
            for provided in (name, *item.get("p", "").split()):
                providers.setdefault(unversioned(provided), []).append(name)
    selected: dict[str, dict] = {}
    pending = list(requested)
    while pending:
        dependency = pending.pop()
        if dependency.startswith("!"):
            continue
        requirement = unversioned(dependency)
        candidates = providers.get(requirement, [])
        if not candidates:
            raise ValueError(f"no provider for {dependency}")
        # Prefer an exact package, then an already selected provider. The
        # remaining deterministic choice is recorded in the resulting lock.
        name = requirement if requirement in packages else next(
            (name for name in candidates if name in selected),
            sorted(candidates, key=lambda value: (len(value), value))[0])
        if name in ambiguous:
            raise ValueError(f"selected package has multiple index versions and needs an explicit choice: {name}")
        if name in selected:
            continue
        item = packages[name]
        selected[name] = item
        pending.extend(item.get("D", "").split())
    result = []
    for name, item in sorted(selected.items()):
        result.append({
            "name": name, "version": item["V"], "architecture": "aarch64",
            "repository": item["repository"],
            "url": f"{ORIGIN}/{branch}/{item['repository']}/aarch64/{name}-{item['V']}.apk",
            "license": item.get("L", ""), "upstream": item.get("U", ""),
            "source_package": item.get("o", name), "apk_index_checksum": item.get("C", ""),
            "source_build_commit": item.get("c", ""),
            "source_recipe": (f"https://gitlab.alpinelinux.org/alpine/aports/-/blob/{item['c']}/"
                              f"{item['repository']}/{item.get('o', name)}/APKBUILD") if item.get("c") else "",
            "dependencies": item.get("D", "").split(),
            "installed_bytes": int(item.get("I", "0")),
        })
    return {"schema": 1, "distribution": "Alpine Linux", "branch": branch,
            "architecture": "aarch64", "requested": requested, "indexes": indexes,
            "packages": result,
            "note": "Archives are runtime/build inputs; no package scripts are executed and guest compatibility is not implied."}


def download(item: dict, *, pin: bool) -> dict:
    archive = THIRD_PARTY / "distfiles" / f"{item['name']}-{item['version']}.apk"
    if archive.is_file():
        data = archive.read_bytes()
    else:
        data = fetch(item["url"])
    actual = sha256(data)
    if not pin and (actual != item.get("sha256") or len(data) != item.get("bytes")):
        raise ValueError(f"archive identity mismatch: {archive.name}")
    if pin:
        item = dict(item, sha256=actual, bytes=len(data))
    archive.parent.mkdir(parents=True, exist_ok=True)
    if not archive.exists():
        temporary = archive.with_suffix(".tmp")
        temporary.write_bytes(data)
        temporary.replace(archive)
    return item


def extract(archive_path: Path, destination: Path) -> int:
    count = 0
    root = destination.resolve()
    with tarfile.open(archive_path, "r:gz", ignore_zeros=True) as archive:
        for member in archive:
            name = PurePosixPath(member.name)
            if not name.parts or name.parts[0].startswith("."):
                continue
            if name.is_absolute() or ".." in name.parts:
                raise ValueError(f"unsafe archive path: {member.name}")
            # The desktop target dynamically links the upstream libraries. In
            # particular Qt's developer archive contains almost a gigabyte of
            # static language-server tooling that is not an input to this port.
            if member.isfile() and name.suffix == ".a":
                continue
            target = root.joinpath(*name.parts)
            if not target.parent.resolve().is_relative_to(root):
                raise ValueError(f"archive parent leaves sysroot: {member.name}")
            target.parent.mkdir(parents=True, exist_ok=True)
            if member.isdir():
                target.mkdir(exist_ok=True)
            elif member.issym():
                link = PurePosixPath(member.linkname)
                # Absolute guest symlinks become equivalent relative links so
                # a host compiler cannot follow them outside the sysroot.
                value = os.path.relpath(root.joinpath(*link.parts[1:]), target.parent) \
                    if link.is_absolute() else member.linkname
                if not (target.parent / value).resolve().is_relative_to(root):
                    raise ValueError(f"unsafe symlink: {member.name}")
                if target.is_symlink() or target.is_file():
                    target.unlink()
                target.symlink_to(value)
            elif member.islnk():
                source = root / member.linkname
                if not source.resolve().is_relative_to(root) or not source.is_file():
                    raise ValueError(f"unsafe or unordered hardlink: {member.name}")
                if target.is_symlink() or target.is_file():
                    target.unlink()
                os.link(source, target)
            elif member.isfile():
                source = archive.extractfile(member)
                if source is None:
                    raise ValueError(f"missing file contents: {member.name}")
                # Some public headers are mode 0444. Replace the old directory
                # entry instead of attempting to write through it on a repeat
                # extraction; do not follow existing symbolic links.
                if target.is_symlink() or target.is_file():
                    target.unlink()
                with target.open("wb") as output:
                    while block := source.read(1024 * 1024):
                        output.write(block)
                target.chmod(member.mode & 0o777)
                count += 1
            else:
                raise ValueError(f"unsupported archive entry: {member.name}")
    return count


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--resolve", action="store_true")
    parser.add_argument("--branch", default="v3.22")
    parser.add_argument("--packages", nargs="+", default=[
        "qt6-qtbase-dev", "qt6-qtdeclarative-dev", "qt6-qtdeclarative", "qt6-qtwayland", "libstdc++-dev", "musl-dev",
        "dbus", "font-dejavu", "kwin", "plasma-workspace", "plasma-desktop",
        "breeze-icons", "breeze-cursors", "breeze", "kquickcharts", "kpipewire", "plasma-pa"])
    parser.add_argument("--jobs", type=int, default=4)
    parser.add_argument("--no-extract", action="store_true")
    args = parser.parse_args()
    if not 1 <= args.jobs <= 8:
        parser.error("--jobs must be between 1 and 8")
    lock_path = THIRD_PARTY / "PACKAGES.json"
    lock = resolve(args.branch, args.packages) if args.resolve else json.loads(lock_path.read_text())
    print(f"Fetching {len(lock['packages'])} pinned AArch64 packages", flush=True)
    with concurrent.futures.ThreadPoolExecutor(max_workers=args.jobs) as pool:
        futures = [pool.submit(download, item, pin=args.resolve) for item in lock["packages"]]
        lock["packages"] = [future.result() for future in futures]
    if args.resolve:
        lock_path.parent.mkdir(parents=True, exist_ok=True)
        lock_path.write_text(json.dumps(lock, indent=2) + "\n")
    if not args.no_extract:
        destination = BUILD / "sysroot"
        destination.mkdir(parents=True, exist_ok=True)
        count = 0
        for item in lock["packages"]:
            count += extract(THIRD_PARTY / "distfiles" / f"{item['name']}-{item['version']}.apk", destination)
        print(f"Extracted {count} regular files into {destination}; no scripts executed", flush=True)
    print(json.dumps({"packages": len(lock["packages"]),
                      "archive_bytes": sum(item["bytes"] for item in lock["packages"]),
                      "lock": str(lock_path)}, indent=2))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
