#!/usr/bin/env bash
# Native Kamome GUI profile. See docs/DESKTOP.md for the tested session scope.
set -euo pipefail
cd "$(dirname "$0")/.."
QEMU="${QEMU:-qemu-system-aarch64}"
desktop_archive="$(pwd)/build/desktop/runtime.kar"
if [[ ! -f build/kernel.elf || ! -f "$desktop_archive" ]]; then
  echo 'Missing kernel or desktop runtime archive; see make desktop-build.' >&2
  exit 1
fi
if ! qemu_path="$(command -v "$QEMU")"; then
  echo 'Set QEMU to a qemu-system-aarch64 executable with virtio-gpu support.' >&2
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
qemu_accel_help="$("$qemu_path" -accel help 2>/dev/null || true)"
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
desktop_display="${KAMOME_DISPLAY:-}"
if [[ -z "$desktop_display" ]]; then
  if [[ "$host_os" == Darwin ]]; then desktop_display=cocoa; else desktop_display=gtk; fi
fi
desktop_autostart=1
resume_mode=auto
while [[ $# -gt 0 ]]; do
  case "$1" in
    --headless) desktop_display=none ;;
    --manual) desktop_autostart=0 ;;
    --cold) resume_mode=cold ;;
    --resume) resume_mode=require ;;
    --prepare-resume) resume_mode=prepare ;;
    *) break ;;
  esac
  shift
done
echo "Starting Kamome with 3072 MiB RAM, ${kamome_cpus} vCPU(s), ${kamome_accel} acceleration, virtio GPU, keyboard and mouse." >&2
desktop_profile=qt
if [[ -f build/desktop/archive-manifest.json ]]; then
  desktop_manifest="$(cat build/desktop/archive-manifest.json)"
  if [[ "$desktop_manifest" == *'"profile": "kde"'* ]]; then
    desktop_profile=kde
  elif [[ "$desktop_manifest" == *'"profile": "compositor"'* ]]; then
    desktop_profile=compositor
  fi
fi
bootargs=kamome.desktop=1
resume_args=(--qemu "$qemu_path" --accel "$kamome_accel" --cpus "$kamome_cpus")
if [[ "$resume_mode" == prepare || "$resume_mode" == require ]]; then
  if [[ "$desktop_profile" != kde || "$desktop_autostart" != 1 ]]; then
    echo 'Desktop resume requires an autostarting KDE profile.' >&2
    exit 2
  fi
fi
if [[ "$resume_mode" == prepare ]]; then
  if [[ $# -ne 0 ]]; then
    echo 'Prepare the desktop checkpoint with the standard QEMU machine configuration.' >&2
    exit 2
  fi
  exec python3 scripts/desktop_resume.py prepare "${resume_args[@]}"
fi

desktop_state=
if [[ "$desktop_profile" == kde && "$desktop_autostart" == 1 ]] &&
   { [[ "$resume_mode" == require ]] || [[ "$resume_mode" == auto && $# -eq 0 && -d build/desktop/resume ]]; }; then
  desktop_state="$(python3 scripts/desktop_resume.py locate "${resume_args[@]}")" || desktop_state=
  if [[ -z "$desktop_state" && "$resume_mode" == require ]]; then
    echo 'No matching desktop checkpoint. Run bash scripts/run_desktop.sh --prepare-resume.' >&2
    exit 1
  fi
fi

case "$desktop_profile" in
  kde)
    if [[ "$desktop_autostart" == 1 ]]; then
      bootargs+=' kamome.session=plasma'
      if [[ -n "$desktop_state" ]]; then
        echo 'Restoring the ready Plasma desktop. Press Enter in the serial console for a prompt.' >&2
      else
        echo 'PID 1 starts Plasma automatically. Session log: /tmp/kamome-plasma-session.log.' >&2
      fi
    else
      echo 'In the normal system shell run: /share/kamome/start-kde.sh --plasma' >&2
    fi
    ;;
  compositor) echo 'In the normal system shell run: /share/kamome/start-kde.sh --compositor-test' >&2 ;;
  *) echo 'In the normal system shell run: /share/kamome/start-qt.sh' >&2 ;;
esac
echo 'Use initctl poweroff to shut down; Ctrl-A then X also exits QEMU.' >&2
qemu_command=("$qemu_path" \
  -machine virt,secure=off,virtualization=off,gic-version=2 \
  "${accel_args[@]}" "${cpu_args[@]}" -m 3072M -smp "$kamome_cpus" -nic none \
  -global virtio-mmio.force-legacy=false -device virtio-rng-device \
  -device virtio-gpu-device -device virtio-keyboard-device -device virtio-mouse-device \
  -device "loader,file=$desktop_archive,addr=0xc0000000,force-raw=on" \
  -display "$desktop_display" -monitor none -serial mon:stdio \
  -append "$bootargs" -kernel build/kernel.elf "$@")
if [[ -n "$desktop_state" ]]; then
  exec python3 scripts/desktop_resume.py launch "$desktop_state" -- "${qemu_command[@]}"
fi
exec "${qemu_command[@]}"
