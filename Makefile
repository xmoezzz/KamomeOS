.PHONY: all build run rescue test smp-test stress posix-test posix-stress shell-test shell-stress \
 signal-test pthread-test rust-shell-test ipc-test init-test mmap-test wayland-test \
 linux-memory-test process-control-test netlink-test namespace-test filesystem-test \
 device-test nsfs-test proc-tasks-test mqueue-test exec-test seqpacket-test devpts-test go-test \
 vfs-test heap-test entropy-test cgroup-test namespace-core-test proc-core-test release-tools-test \
 docker-versions docker-daemon docker-test docker-init-test dynamic-test graphics-test dbus-test desktop-test boot-archive-test \
 desktop-fetch desktop-build compositor-build kde-build desktop-power desktop-power-test desktop-tools desktop-tools-test desktop-run compositor-test kwin-test plasma-test plasma-autostart-test cache-test \
 test-all verify-release package image source-package image-package checkpoint checkpoint-tools-test clean
all: build
build:
	bash scripts/build.sh
# Normal boot uses 2048 MiB; desktop-run adds a separate immutable archive
# window in the 3072 MiB profile. Both retain the same 1024 MiB physical pool.
run:
	bash scripts/run.sh
rescue:
	bash scripts/run.sh --rescue
test:
	python3 Tests/test_qemu.py --log build/test-uart.log
smp-test:
	python3 Tests/test_smp.py --log build/smp-uart.log
stress:
	python3 Tests/test_qemu.py --stress --log build/stress-uart.log
posix-test:
	python3 Tests/test_posix.py --log build/posix-uart.log
posix-stress:
	python3 Tests/test_posix.py --stress --log build/posix-stress-uart.log
shell-test:
	python3 Tests/test_shell.py --log build/shell-uart.log
shell-stress:
	python3 Tests/test_shell.py --stress --log build/shell-stress-uart.log
signal-test:
	python3 Tests/test_signals.py --log build/signal-uart.log
pthread-test:
	python3 Tests/test_pthreads.py --cycles 3 --log build/pthread-uart.log
rust-shell-test:
	python3 Tests/test_rust_shell.py --log build/rust-shell-uart.log
ipc-test:
	python3 Tests/test_ipc.py --cycles 2 --log build/ipc-uart.log
init-test:
	python3 Tests/test_init.py --log build/init-uart.log
mmap-test:
	python3 Tests/test_mmap.py --archive build/desktop/runtime.kar --cycles 2 --timeout 120 --log build/mmap-uart.log
wayland-test:
	python3 Tests/test_wayland.py --log build/wayland-uart.log
linux-memory-test:
	python3 Tests/test_linux_memory.py --cycles 2 --log build/linux-memory-uart.log
process-control-test:
	python3 Tests/test_process_control.py --cycles 2 --log build/process-control-uart.log
netlink-test:
	python3 Tests/test_netlink.py --cycles 2 --log build/netlink-uart.log
namespace-test:
	python3 Tests/test_namespace_guest.py --cycles 2 --log build/namespaces-uart.log
filesystem-test:
	python3 Tests/test_filesystem.py --archive build/desktop/runtime.kar --cycles 2 --log build/filesystem-uart.log
device-test:
	python3 Tests/test_devices.py --cycles 2 --log build/devices-uart.log
nsfs-test:
	python3 Tests/test_nsfs.py --cycles 2 --log build/nsfs-uart.log
proc-tasks-test:
	python3 Tests/test_proc_tasks.py --cycles 2 --log build/proc-tasks-uart.log
mqueue-test:
	python3 Tests/test_mqueues.py --cycles 2 --log build/mqueue-uart.log
exec-test:
	python3 Tests/test_exec.py --cycles 2 --log build/exec-uart.log
seqpacket-test:
	python3 Tests/test_seqpacket.py --cycles 2 --log build/seqpacket-uart.log
devpts-test:
	python3 Tests/test_devpts.py --cycles 2 --log build/devpts-uart.log
go-test:
	python3 Tests/test_go.py --mode all --cycles 2 --log build/go-uart.log
vfs-test:
	bash Tests/host_vfs/run.sh
heap-test:
	bash Tests/host_heap/run.sh
entropy-test:
	bash Tests/host_entropy/run.sh
cgroup-test:
	bash Tests/host_cgroups/run.sh
namespace-core-test:
	python3 Tests/test_namespaces.py
proc-core-test:
	python3 Tests/test_procfiles.py
release-tools-test:
	python3 Tests/test_release_tools.py
docker-versions:
	python3 Tests/test_docker.py --phase versions
docker-daemon:
	python3 Tests/test_docker.py --phase daemon
docker-test:
	python3 Tests/test_docker.py --phase container
docker-init-test:
	python3 Tests/test_docker_init.py --timeout 180 --log build/docker-init-uart.log
# The optional desktop build consumes the static upstream toolchain from make
# build and requires CLANG. No desktop fetch/build is added to the default build.
desktop-fetch:
	python3 scripts/fetch_desktop.py
desktop-build: desktop-fetch
	bash scripts/build_dynamic.sh
	bash scripts/build_graphics.sh
	bash scripts/build_dbus.sh
	bash scripts/build_desktop.sh
	python3 scripts/build_desktop_archive.py --profile qt --with-dbus --extra-manifest build/graphics/manifest.json
compositor-build: desktop-build
	bash scripts/build_compositor.sh
	python3 scripts/build_desktop_archive.py --profile compositor --with-dbus --extra-manifest build/graphics/manifest.json
kde-build: desktop-build
	bash scripts/build_compositor.sh
	python3 scripts/prepare_kwayland_tools.py
	bash scripts/build_kwayland.sh
	bash scripts/build_cache_probe.sh
	python3 scripts/build_mime.py
	python3 scripts/build_desktop_power.py
	python3 scripts/build_desktop_archive.py --profile kde --with-dbus --extra-manifest build/graphics/manifest.json
desktop-power:
	python3 scripts/build_desktop_power.py
	python3 scripts/install_desktop_tools.py --power
desktop-power-test:
	python3 Tests/test_desktop_power.py
desktop-tools:
	python3 scripts/build_desktop_tools.py
	python3 scripts/install_desktop_tools.py
desktop-tools-test:
	python3 Tests/test_desktop_tools.py
desktop-run:
	bash scripts/run_desktop.sh
dynamic-test:
	python3 Tests/test_dynamic.py --archive build/desktop/runtime.kar --cycles 2 --log build/dynamic-uart.log
graphics-test:
	python3 Tests/test_graphics.py --archive build/desktop/runtime.kar --cycles 2 --log build/graphics-uart.log --screenshot build/graphics-screen.ppm
dbus-test:
	python3 Tests/test_dbus.py --archive build/desktop/runtime.kar --timeout 180 --cycles 2 --log build/dbus-uart.log --report build/dbus-release-report.json
desktop-test:
	python3 Tests/test_desktop.py --archive build/desktop/runtime.kar --session qt --timeout 180 --log build/desktop-uart.log --screenshot build/desktop-screen.ppm
compositor-test:
	python3 Tests/test_desktop.py --archive build/desktop/runtime.kar --session wayland --timeout 180 --log build/compositor-uart.log --screenshot build/compositor-screen.ppm
kwin-test:
	python3 Tests/test_desktop.py --archive build/desktop/runtime.kar --session kwin --timeout 180 --log build/kwin-uart.log --screenshot build/kwin-screen.ppm
plasma-test:
	python3 Tests/test_plasma.py --archive build/desktop/runtime.kar --timeout 180 --log build/plasma-uart.log --report build/plasma-release-report.json --screenshot build/plasma-screen.ppm
plasma-autostart-test:
	python3 Tests/test_plasma_autostart.py
cache-test:
	python3 Tests/test_cache.py --archive build/desktop/runtime.kar --timeout 90 --cycles 2 --log build/cache-uart.log
boot-archive-test:
	python3 Tests/test_boot_archive.py --timeout 10 --log build/boot-archive-uart.log
test-all: test stress posix-test posix-stress shell-test shell-stress signal-test \
 pthread-test rust-shell-test ipc-test init-test mmap-test wayland-test \
 linux-memory-test process-control-test netlink-test namespace-test filesystem-test \
 device-test nsfs-test proc-tasks-test mqueue-test exec-test seqpacket-test devpts-test go-test \
 vfs-test heap-test entropy-test cgroup-test namespace-core-test proc-core-test release-tools-test docker-test docker-init-test \
 dynamic-test graphics-test dbus-test desktop-test compositor-test kwin-test plasma-test cache-test boot-archive-test
verify-release:
	python3 scripts/verify_release.py
package:
	python3 scripts/package_release.py
image:
	+bash scripts/build_image.sh "$(MAKE)"
source-package:
	python3 scripts/package_distribution.py source
image-package:
	python3 scripts/package_distribution.py image
checkpoint:
	python3 scripts/package_checkpoint.py
checkpoint-tools-test:
	python3 Tests/test_checkpoint_tools.py
clean:
	rm -rf build
