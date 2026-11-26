#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
QEMU="${QEMU:-qemu-system-aarch64}"
if [[ ! -f build/kernel.elf ]]; then
  echo 'Missing build/kernel.elf; run make build first.' >&2
  exit 1
fi
if ! command -v "$QEMU" >/dev/null 2>&1; then
  echo 'Missing qemu-system-aarch64. macOS: brew install qemu. Debian/Ubuntu: install qemu-system-arm.' >&2
  exit 1
fi
kamome_cpus="${KAMOME_CPUS:-4}"
if [[ ! "$kamome_cpus" =~ ^[1-4]$ ]]; then
  echo 'KAMOME_CPUS must be an integer from 1 through 4.' >&2
  exit 2
fi

kamome_accel="${KAMOME_ACCEL:-auto}"
host_os="$(uname -s 2>/dev/null || echo unknown)"
host_arch="$(uname -m 2>/dev/null || echo unknown)"
qemu_accel_help="$($QEMU -accel help 2>/dev/null || true)"
accel_args=()
cpu_args=()
case "$kamome_accel" in
  auto)
    if [[ "$host_os" == Darwin && ( "$host_arch" == arm64 || "$host_arch" == aarch64 ) && "$qemu_accel_help" == *hvf* ]]; then
      # Kamome currently programs a GICv2 CPU interface directly.  QEMU's
      # userspace irqchip keeps that interface while still using HVF for CPU
      # execution on Apple Silicon.
      accel_args=(-accel hvf,kernel-irqchip=off)
      cpu_args=(-cpu host)
      kamome_accel=hvf
    else
      accel_args=(-accel tcg,thread=multi)
      cpu_args=(-cpu cortex-a53)
      kamome_accel=tcg
    fi
    ;;
  hvf)
    accel_args=(-accel hvf,kernel-irqchip=off)
    cpu_args=(-cpu host)
    ;;
  tcg)
    accel_args=(-accel tcg,thread=multi)
    cpu_args=(-cpu cortex-a53)
    ;;
  *)
    echo 'KAMOME_ACCEL must be auto, hvf, or tcg.' >&2
    exit 2
    ;;
esac
echo "Starting Kamome with 2048 MiB RAM, ${kamome_cpus} vCPU(s), ${kamome_accel} acceleration and BusyBox ash. Use initctl poweroff, or press Ctrl-A then X. Use --rescue for kernel diagnostics." >&2
if [[ "${1:-}" == '--rescue' ]]; then
  shift
  set -- -append kamome.rescue=1 "$@"
fi
# The linked image reserves a 256 MiB heap and 1024 MiB page pool; keep the
# machine RAM consistent with Arch/aarch64/linker.ld and the Docker guest tests.
exec "$QEMU" \
  -machine virt,secure=off,virtualization=off,gic-version=2 \
  "${accel_args[@]}" "${cpu_args[@]}" -m 2048M -smp "$kamome_cpus" -nic none \
  -global virtio-mmio.force-legacy=false -device virtio-rng-device \
  -display none -monitor none -serial mon:stdio \
  -kernel build/kernel.elf "$@"
