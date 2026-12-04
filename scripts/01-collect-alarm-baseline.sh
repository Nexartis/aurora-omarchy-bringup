#!/usr/bin/env bash
# Collect a complete bare-metal Aurora ALARM baseline receipt on apple,j714s
# before layering Omarchy Linux. Read-only except writing the receipt file.
set -euo pipefail

[[ $(id -u) == 0 ]] || { echo "Run as root (sudo $0) so /boot/efi and dmesg are readable" >&2; exit 1; }

OUT_DIR=${OUT_DIR:-/mnt/bridge/inbox-mac}
OUT_FILE=${OUT_FILE:-"$OUT_DIR/01-alarm-baseline.md"}
mkdir -p "$(dirname "$OUT_FILE")"

section() {
  printf '\n## %s\n\n```text\n' "$1"
}

end_section() {
  printf '```\n'
}

run_cap() {
  "$@" 2>&1 || printf '(exited %d)\n' "$?"
}

{
  printf '# J714s Aurora ALARM Baseline Receipt\n\n'
  printf -- '- Generated UTC: `%s`\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  printf -- '- Hostname: `%s`\n' "$(uname -n)"
  printf -- '- Online CPUs (`nproc`): `%s` (expect 18 on J714s; 1 indicates CTXR exec-window issue alarm-aurora#539)\n' "$(nproc 2>&1 || echo unknown)"

  section "Kernel, CPUs, CTXR Exec Window & Device Tree"
  run_cap uname -a
  dmesg 2>&1 | grep -iE 'ctxr|cpufreq|macsmc|boot-ctxr' | tail -n 30 || true
  printf -- '--- compatible ---\n'
  if [[ -r /proc/device-tree/compatible ]]; then
    tr '\0' '\n' < /proc/device-tree/compatible
    printf '\n'
  else
    printf '(missing /proc/device-tree/compatible)\n'
  fi
  printf -- '--- os-fw-version ---\n'
  if [[ -r /proc/device-tree/chosen/asahi,os-fw-version ]]; then
    tr '\0' '\n' < /proc/device-tree/chosen/asahi,os-fw-version
    printf '\n'
  else
    printf '(missing asahi,os-fw-version)\n'
  fi
  end_section

  section "ESP & Dual-Limine Pre-Check"
  run_cap ls -la /boot/efi /boot/efi/m1n1 /boot/efi/EFI/BOOT /boot/efi/Aurora/limine
  if [[ -f /boot/efi/Aurora/limine/state ]]; then
    printf 'WARNING: /boot/efi/Aurora/limine/state EXISTS: %s\n' "$(cat /boot/efi/Aurora/limine/state)"
  else
    printf 'OK: /boot/efi/Aurora/limine/state absent\n'
  fi
  if [[ -f /boot/efi/limine.conf ]]; then
    printf -- '--- /boot/efi/limine.conf ---\n'
    cat /boot/efi/limine.conf
  fi
  end_section

  section "Storage & Partitions"
  run_cap lsblk -f
  end_section

  section "Apple N1 Centauri Wi-Fi & Bluetooth"
  run_cap ip -brief addr
  if command -v iwctl >/dev/null 2>&1; then
    run_cap iwctl station list
  fi
  if command -v bluetoothctl >/dev/null 2>&1; then
    run_cap bluetoothctl show
  fi
  dmesg 2>&1 | grep -iE 'centauri|j714s-ftab|brcm' | tail -n 40 || true
  end_section

  section "GPU & Display"
  run_cap ls -la /sys/class/drm /dev/dri/by-path
  if command -v vulkaninfo >/dev/null 2>&1; then
    run_cap vulkaninfo --summary
  fi
  end_section

  section "M5 Deep Sleep & Power Policy"
  run_cap cat /sys/power/mem_sleep
  run_cap systemctl status aurora-m5-sleep-policy.service --no-pager
  run_cap journalctl -t aurora-m5-sleep -b --no-pager
  end_section

  section "Pre-speakerguardd Audio Safety State"
  run_cap aplay -l
  run_cap arecord -l
  if command -v amixer >/dev/null 2>&1; then
    run_cap amixer -c AppleJ714 cget "name='Speaker Playback Mux'"
    amixer -c AppleJ714 controls 2>&1 | grep -E 'Speaker Volume|Amp Fault|Speaker Protection' || true
  fi
  end_section

  section "Installed Packages & System Health"
  run_cap systemctl --failed --no-pager
  dmesg -l err,crit,alert,emerg 2>&1 | tail -n 60 || true
  printf -- '--- pacman -Q (aurora/linux/limine/mesa/audio) ---\n'
  pacman -Q 2>&1 | grep -iE 'aurora|asahi|linux|limine|mesa|vulkan|speakerguard|pipewire|alsa|fprint' || true
  end_section
} > "$OUT_FILE"

printf 'Baseline receipt written to %s\n' "$OUT_FILE"
