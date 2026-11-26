#!/usr/bin/env python3
"""Build the real guest runtime archive and its exact per-file provenance.

Shared libraries are selected by the actual ELF DT_NEEDED graph. Build tools,
headers and unneeded distro applications are not copied into the guest. Archive
records retain ordinary file/symlink semantics; no guest execution is emulated.
"""
from __future__ import annotations

import argparse
import hashlib
import json
import os
import posixpath
import shlex
from pathlib import Path, PurePosixPath
import struct

ROOT = Path(__file__).resolve().parent.parent
BUILD = ROOT / "build/desktop"
SYSROOT = BUILD / "sysroot"
MAGIC = b"KAMOMEAR"
HEADER = struct.Struct("<8sIIQII")
RECORD = struct.Struct("<IIIIQQ")


def digest(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def elf_dependencies(path: Path) -> tuple[str | None, list[str], list[str]]:
    data = path.read_bytes()
    if not data.startswith(b"\x7fELF"):
        return None, [], []
    if data[:6] != b"\x7fELF\x02\x01" or len(data) < 64:
        raise ValueError(f"not little-endian ELF64: {path}")
    header = struct.unpack_from("<16sHHIQQQIHHHHHH", data)
    if header[2] != 183 or header[9] != 56:
        raise ValueError(f"not AArch64 ELF: {path}")
    segments = []
    for i in range(header[10]):
        offset = header[5] + i * header[9]
        if offset > len(data) - 56:
            raise ValueError(f"invalid program headers: {path}")
        segments.append(struct.unpack_from("<IIQQQQQQ", data, offset))
    interpreter = None
    dynamic = None
    for segment in segments:
        kind, _, offset, _, _, size, _, _ = segment
        if offset > len(data) or size > len(data) - offset:
            raise ValueError(f"invalid ELF segment: {path}")
        if kind == 3:
            interpreter = data[offset:offset + size].rstrip(b"\0").decode()
        elif kind == 2:
            dynamic = data[offset:offset + size]
    if dynamic is None:
        return interpreter, [], []
    needed = []
    search = {}
    table = None
    length = None
    for i in range(0, len(dynamic) - 15, 16):
        tag, value = struct.unpack_from("<qQ", dynamic, i)
        if tag == 0:
            break
        if tag == 1:
            needed.append(value)
        elif tag == 5:
            table = value
        elif tag == 10:
            length = value
        elif tag in (15, 29):
            search[tag] = value
    if not needed:
        return interpreter, [], []
    if table is None or length is None:
        raise ValueError(f"missing dynamic string table: {path}")
    strings = None
    for segment in segments:
        kind, _, offset, address, _, size, _, _ = segment
        if kind == 1 and address <= table and table - address <= size and length <= size - (table - address):
            start = offset + table - address
            strings = data[start:start + length]
            break
    if strings is None:
        raise ValueError(f"dynamic string table is not file-backed: {path}")
    def string(offset: int) -> str:
        if offset >= len(strings) or b"\0" not in strings[offset:]:
            raise ValueError(f"invalid dynamic string: {path}")
        return strings[offset:strings.index(b"\0", offset)].decode()
    search_offset = search.get(29, search.get(15))
    directories = string(search_offset).split(":") if search_offset is not None else []
    return interpreter, [string(offset) for offset in needed], directories


def guest_name(value: str) -> str:
    path = PurePosixPath(value)
    if not path.is_absolute() or str(path) != value or len(path.parts) < 2:
        raise ValueError(f"noncanonical guest path: {value}")
    if any(part in (".", "..") for part in path.parts[1:]):
        raise ValueError(f"invalid guest path: {value}")
    encoded = value.encode()
    if len(encoded) > 256 or any(len(part.encode()) > 127 for part in path.parts[1:]) or b"\0" in encoded:
        raise ValueError(f"guest path exceeds the current kernel bounds: {value}")
    return value


def write_record(write, name: str, kind: int, mode: int, data: bytes) -> None:
    path = name.encode()
    if len(data) > 256 * 1024 * 1024:
        raise ValueError(f"file exceeds the immutable boot-file limit: {name}")
    data_offset = (RECORD.size + len(path) + 15) & ~15
    span = (data_offset + len(data) + 15) & ~15
    write(RECORD.pack(kind, mode, len(path), 0, len(data), span))
    write(path)
    write(bytes(data_offset - RECORD.size - len(path)))
    write(data)
    write(bytes(span - data_offset - len(data)))


class Bundle:
    def __init__(self) -> None:
        self.entries: dict[str, dict] = {}
        self.visited: set[str] = set()

    def add_directory(self, name: str) -> None:
        if name == "/":
            return
        name = guest_name(name)
        self.add_directory(str(PurePosixPath(name).parent))
        existing = self.entries.get(name)
        if existing is not None and existing["kind"] != 2:
            raise ValueError(f"directory conflicts with a file: {name}")
        self.entries[name] = {"kind": 2, "mode": 0o755, "data": b""}

    def add(self, name: str, item: dict) -> None:
        name = guest_name(name)
        self.add_directory(str(PurePosixPath(name).parent))
        prior = self.entries.get(name)
        if prior is not None and any(prior[key] != item[key] for key in ("kind", "mode", "data")):
            raise ValueError(f"conflicting archive contents: {name}")
        self.entries[name] = item

    def manifest(self, path: Path) -> None:
        manifest = json.loads(path.read_text())
        for name, source in manifest["files"].items():
            if "symlink" in source:
                self.add(name, {"kind": 3, "mode": 0o777, "data": source["symlink"].encode()})
            else:
                local = ROOT / source["path"]
                data = local.read_bytes()
                if len(data) != source["bytes"] or digest(data) != source["sha256"]:
                    raise ValueError(f"input no longer matches manifest: {local}")
                self.add(name, {"kind": 1, "mode": source.get("mode", local.stat().st_mode & 0o777),
                                "data": data, "source": source["path"]})

    def system_file(self, name: str) -> None:
        name = guest_name(name)
        if name in self.visited:
            return
        self.visited.add(name)
        component = self.entries.get(name)
        if component is not None and component["kind"] == 1 \
                and not component.get("source", "").startswith("build/desktop/sysroot/"):
            # A checked project component can deliberately replace one pinned
            # distribution library. Keep its own artifact provenance and walk
            # its real dependency graph instead of silently restoring the APK.
            self.dependencies(ROOT / component["source"], guest=name)
            return
        local = SYSROOT / name.lstrip("/")
        resolved = local.resolve(strict=True)
        if not resolved.is_relative_to(SYSROOT.resolve()):
            raise ValueError(f"sysroot link escaped: {name}")
        if local.is_symlink():
            target = os.readlink(local)
            self.add(name, {"kind": 3, "mode": 0o777, "data": target.encode()})
            # Retain every intermediate link, not just the final regular file:
            # libfoo.so -> libfoo.so.1 -> libfoo.so.1.2 must remain resolvable.
            immediate = posixpath.normpath(posixpath.join(posixpath.dirname(name), target))
            self.system_file(immediate)
            return
        if not local.is_file():
            raise ValueError(f"missing runtime file: {name}")
        self.add(name, {"kind": 1, "mode": local.stat().st_mode & 0o777,
                        "data": local.read_bytes(), "source": local.relative_to(ROOT).as_posix()})
        self.dependencies(local)

    def dependencies(self, path: Path, *, guest: str | None = None) -> None:
        interpreter, needed, search = elf_dependencies(path)
        if interpreter:
            self.system_file(interpreter)
        directories = []
        for value in search:
            if "$ORIGIN" in value or "${ORIGIN}" in value:
                if guest is not None:
                    origin = posixpath.dirname(guest_name(guest))
                elif path.is_relative_to(SYSROOT):
                    origin = "/" + path.parent.relative_to(SYSROOT).as_posix()
                else:
                    raise ValueError(f"project ELF needs an explicit guest RPATH origin: {path}")
                value = value.replace("${ORIGIN}", origin).replace("$ORIGIN", origin)
            if not value.startswith("/") or "$" in value:
                raise ValueError(f"unsupported runtime library search path {value!r}: {path}")
            directories.append(SYSROOT / posixpath.normpath(value).lstrip("/"))
        directories.extend((SYSROOT / "lib", SYSROOT / "usr/lib"))
        for library in needed:
            candidates = [directory / library for directory in directories]
            selected = next((path for path in candidates if path.exists()), None)
            if selected is None:
                raise ValueError(f"missing {library}, needed by {path}")
            self.system_file("/" + selected.relative_to(SYSROOT).as_posix())

    def system_tree(self, name: str, *, optional: bool = False) -> None:
        directory = SYSROOT / name.lstrip("/")
        if optional and not directory.exists():
            return
        if not directory.is_dir():
            raise ValueError(f"missing runtime directory: {name}")
        self.add_directory(name)
        for local in sorted(directory.rglob("*")):
            # Developer type information and static archives are not runtime
            # input. Original source files and compiled QML plugins remain.
            if any(part.startswith("objects-") or part in ("CMakeFiles", "cmake")
                   for part in local.relative_to(directory).parts):
                continue
            if name == "/usr/lib/qt6/qml" and local.relative_to(directory).parts[0] in ("QtWebEngine", "QtWebChannel"):
                # The initial desktop has no web engine. Its separate Chromium
                # process needs additional sandbox/network/browser acceptance.
                continue
            if name == "/usr/share/kf6" and local.relative_to(directory).parts[0] == "kdoctools":
                continue
            if local.suffix in (".qmltypes", ".a", ".prl", ".o", ".cmake", ".h", ".hpp", ".cpp"):
                continue
            guest = "/" + local.relative_to(SYSROOT).as_posix()
            if local.is_dir() and not local.is_symlink():
                self.add_directory(guest)
            elif local.is_file() or local.is_symlink():
                self.system_file(guest)

    def write(self, output: Path, profile: str) -> dict:
        # Parents precede children. Symlinks come last so imports never traverse
        # an archive-created alias while creating another archive entry.
        ordered = sorted(self.entries.items(), key=lambda item: (
            item[1]["kind"] == 3, len(PurePosixPath(item[0]).parts), item[0]))
        if len(ordered) >= 7680:
            raise ValueError("archive leaves insufficient room in the 8192-node desktop VFS")
        body = bytearray()
        index = []
        for name, item in ordered:
            data = item["data"]
            write_record(body.extend, name, item["kind"], item["mode"], data)
            index.append({"path": name, "kind": item["kind"], "mode": item["mode"],
                          "bytes": len(data), "sha256": digest(data),
                          **({"source": item["source"]} if "source" in item else {})})
        data = HEADER.pack(MAGIC, 1, HEADER.size, HEADER.size + len(body), len(ordered), 0) + body
        if len(data) > 1024 * 1024 * 1024:
            raise ValueError("archive exceeds its reserved guest RAM window")
        output.parent.mkdir(parents=True, exist_ok=True)
        temporary = output.with_suffix(".tmp")
        temporary.write_bytes(data)
        temporary.replace(output)
        manifest = {"schema": 1, "profile": profile, "path": output.relative_to(ROOT).as_posix(),
                    "bytes": len(data), "sha256": digest(data), "physical_address": "0xc0000000",
                    "guest_ram_mib": 3072, "read_only": True, "files": index,
                    "guest_execution_passed": False,
                    "note": "This is build provenance only. Consult actual QEMU test results for execution."}
        if "/usr/bin/kamome-tools" in self.entries:
            manifest["desktop_tools"] = True
        if "/usr/bin/kamome-desktop-power" in self.entries:
            manifest["desktop_power"] = True
        (output.parent / "archive-manifest.json").write_text(json.dumps(manifest, indent=2) + "\n")
        return {"file": str(output), "bytes": len(data), "sha256": manifest["sha256"],
                "entries": len(ordered), "profile": profile}


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--profile", choices=("dynamic", "qt", "compositor", "kde"), default="qt")
    parser.add_argument("--with-dbus", action="store_true")
    parser.add_argument("--with-kwin", action="store_true")
    parser.add_argument("--extra-manifest", action="append", type=Path, default=[])
    args = parser.parse_args()
    bundle = Bundle()
    bundle.manifest(ROOT / "build/dynamic/manifest.json")
    if args.with_kwin or args.profile == "kde":
        bundle.manifest(ROOT / "build/kwayland/manifest.json")
    if args.profile in ("qt", "compositor", "kde"):
        bundle.manifest(BUILD / "application-manifest.json")
        bundle.dependencies(BUILD / "kamome-qt-check")
        bundle.system_file("/usr/lib/qt6/plugins/platforms/libqlinuxfb.so")
        for name in ("DejaVuSans.ttf", "DejaVuSansMono.ttf"):
            bundle.system_file("/usr/share/fonts/dejavu/" + name)
        # Alpine's libicudata is a loader stub; Unicode/time-zone resources
        # live in the separately pinned full data package, not its ELF graph.
        for name in ("icudt76l.dat", "LICENSE"):
            bundle.system_file("/usr/share/icu/76.1/" + name)
        # Qt's genuine XML provider loads mime/packages when mime.cache is
        # absent. Keep the upstream database without synthesizing a cache or
        # thousands of per-MIME-type files in the bounded guest VFS.
        bundle.system_file("/usr/share/mime/packages/freedesktop.org.xml")
    if args.profile in ("compositor", "kde"):
        bundle.manifest(ROOT / "build/compositor/manifest.json")
        # Discover actual ELF dependencies of the project bridge by inspecting
        # the manifest, without assuming a host installation layout.
        bridge = json.loads((ROOT / "build/compositor/manifest.json").read_text())
        for name, item in bridge["files"].items():
            if "path" in item:
                bundle.dependencies(ROOT / item["path"], guest=name)
        for name in ("QML", "QtQml", "QtQml/Models", "QtQml/WorkerScript", "QtQuick",
                     "QtQuick/Window", "QtWayland/Compositor", "QtWayland/Compositor/XdgShell"):
            directory = SYSROOT / "usr/lib/qt6/qml" / name
            if not directory.is_dir():
                raise ValueError(f"missing compositor QML module: {name}")
            for local in sorted(directory.iterdir()):
                if local.is_file() and local.suffix != ".qmltypes":
                    bundle.system_file("/" + local.relative_to(SYSROOT).as_posix())
        bundle.system_tree("/usr/lib/qt6/qml/QtWayland/Compositor/qmlfiles", optional=True)
        bundle.system_tree("/usr/share/X11/xkb")
        bundle.system_tree("/usr/share/X11/locale")
        # Qt's SHM cursor path consumes the original Xcursor files. The
        # optional SVG cursor representation is not needed at this fixed scale.
        bundle.system_file("/usr/share/icons/breeze_cursors/index.theme")
        bundle.system_tree("/usr/share/icons/breeze_cursors/cursors")
        bundle.system_file("/usr/lib/qt6/plugins/platforms/libqwayland-generic.so")
        bundle.system_file("/usr/lib/qt6/plugins/wayland-shell-integration/libxdg-shell.so")
    if args.with_kwin or args.profile == "kde":
        bundle.system_file("/usr/bin/kwin_wayland")
        # PipeWire loads SPA factories and context modules with dlopen, so
        # DT_NEEDED alone misses the client loop's support.system factory.
        # These are the factories/modules named by pinned PipeWire 1.4.7's
        # unmodified client.conf, plus context.c's support.dbus default.
        bundle.system_file("/usr/share/pipewire/client.conf")
        for name in ("support", "audioconvert", "videoconvert"):
            bundle.system_tree("/usr/lib/spa-0.2/" + name)
        for name in ("rt", "protocol-native", "client-node", "client-device",
                     "adapter", "metadata", "session-manager"):
            bundle.system_file("/usr/lib/pipewire-0.3/libpipewire-module-" + name + ".so")
        # Supplying real client components does not start an audio server or
        # claim a working sound device, camera or capture backend.
        # The KWin QPA may be built into libkwin; retain a separate plugin if
        # the selected distro provides one, using its actual case-sensitive name.
        for path in (SYSROOT / "usr/lib/qt6/plugins/platforms").iterdir():
            if "kwin" in path.name.lower():
                bundle.system_file("/" + path.relative_to(SYSROOT).as_posix())
    if args.profile == "kde":
        bundle.manifest(ROOT / "build/mime/manifest.json")
        bundle.manifest(ROOT / "build/cache-probe/manifest.json")
        for component in ("desktop-tools", "desktop-power"):
            component_manifest = ROOT / "build" / component / "manifest.json"
            if component_manifest.is_file():
                bundle.manifest(component_manifest)
                for name, item in json.loads(component_manifest.read_text())["files"].items():
                    if item["mode"] == 0o755:
                        bundle.dependencies(ROOT / item["path"], guest=name)
        cache = json.loads((ROOT / "build/cache-probe/manifest.json").read_text())
        for name, item in cache["files"].items():
            if "path" in item:
                bundle.dependencies(ROOT / item["path"], guest=name)
        for name in ("kwin_wayland", "plasmashell", "kbuildsycoca6", "kded6"):
            bundle.system_file("/usr/bin/" + name)
        # KWin matches the real client executable through KService and reads
        # the original Wayland interface declarations from this application.
        bundle.system_file("/usr/share/applications/org.kde.plasmashell.desktop")
        # KProtocolInfo discovers the original protocol metadata embedded in
        # these plugins. desktop:/ forwards real local operations to file:/;
        # its constructor also loads the upstream KDED desktop notifier.
        for name in ("/usr/lib/libexec/kf6/kioworker",
                     "/usr/lib/qt6/plugins/kf6/kio/desktop.so",
                     "/usr/lib/qt6/plugins/kf6/kio/kio_file.so",
                     "/usr/lib/qt6/plugins/kf6/kded/desktopnotifier.so",
                     "/usr/share/kio_desktop/directory.desktop",
                     "/usr/share/kio_desktop/directory.trash"):
            bundle.system_file(name)
        for name in ("/usr/lib/qt6/qml", "/usr/share/plasma", "/usr/share/kwin"):
            bundle.system_tree(name)
        for name in ("/usr/share/kf6", "/usr/share/color-schemes", "/usr/share/kservices6",
                     "/usr/share/kservicetypes6", "/usr/share/kpackage", "/usr/share/config.kcfg",
                     "/etc/xdg/menus"):
            bundle.system_tree(name, optional=True)
        # The real clock data engine uses the upstream time-zone database.
        # Keep the pinned zone files and tables, including their aliases.
        bundle.system_tree("/usr/share/zoneinfo")
        # Supply a real default system zone, without setting TZ in any process:
        # Qt and libc may still honor an explicit per-process configuration.
        bundle.add("/etc/localtime", {"kind": 3, "mode": 0o777,
                                     "data": b"/usr/share/zoneinfo/Etc/UTC"})
        for name in ("imageformats", "iconengines", "platformthemes", "styles",
                     "wayland-decoration-client", "wayland-shell-integration",
                     "kf6/packagestructure", "kf6/kwindowsystem", "kf6/kirigami", "kf6/kscreen",
                     "plasma/applets", "plasma/containmentactions", "kwin/plugins",
                     "org.kde.kdecoration3", "plasma5support/dataengine", "kactivitymanagerd1"):
            bundle.system_tree("/usr/lib/qt6/plugins/" + name, optional=True)
        bundle.system_file("/usr/lib/qt6/plugins/sqldrivers/libqsqlite.so")
        # Publish actual KDE user-bus activation records together with their
        # Qt 6 executables, never a missing placeholder. Alpine's Breeze package
        # also brings Qt 5 styles and activation files into the build sysroot;
        # those belong to a different desktop runtime.
        for service in sorted((SYSROOT / "usr/share/dbus-1/services").glob("org.kde.*.service")):
            selected = False
            for line in service.read_text().splitlines():
                if line.startswith("Exec="):
                    command = shlex.split(line[5:])
                    if not command or not command[0].startswith("/"):
                        raise ValueError(f"service has no absolute executable: {service}")
                    if command[0] == "/usr/bin/kded5":
                        # KIO 5 ships this activation alias without requiring
                        # the optional KDED 5 daemon. This profile uses KDED 6.
                        continue
                    executable = SYSROOT / command[0].lstrip("/")
                    _, needed, _ = elf_dependencies(executable)
                    if any(name.startswith(("libQt5", "libKF5")) for name in needed):
                        continue
                    bundle.system_file(command[0])
                    selected = True
            if selected:
                bundle.system_file("/" + service.relative_to(SYSROOT).as_posix())
        for name in ("/usr/share/icons/breeze/breeze-icons.rcc", "/usr/share/icons/breeze/index.theme",
                     "/usr/lib/qt6/plugins/platforms/libqwayland-generic.so"):
            bundle.system_file(name)
        # Keep the original Breeze wallpaper at this profile's physical output
        # size. The light/dark images and package metadata are unmodified.
        for name in ("metadata.json", "contents/images/1024x768.png",
                     "contents/images_dark/1024x768.png"):
            bundle.system_file("/usr/share/wallpapers/Next/" + name)
    if args.with_dbus:
        bundle.manifest(ROOT / "build/dbus/manifest.json")
        for name in ("/usr/bin/dbus-daemon", "/usr/bin/dbus-send"):
            bundle.system_file(name)
    for manifest in args.extra_manifest:
        bundle.manifest(manifest.resolve())
    print(json.dumps(bundle.write(BUILD / "runtime.kar", args.profile), indent=2))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
