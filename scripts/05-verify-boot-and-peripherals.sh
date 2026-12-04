#!/usr/bin/env bash
# Collect comprehensive J714s initramfs, Touch ID/SEP, GPU/media, USB4/SD,
# and post-sleep hardware verification receipt into /mnt/bridge/inbox-mac/05-boot-and-peripherals.md.
set -euo pipefail

BRIDGE_DIR=${BRIDGE_DIR:-/mnt/bridge}
OUT_FILE=${OUT_FILE:-"$BRIDGE_DIR/inbox-mac/05-boot-and-peripherals.md"}
TARGET_USER=${SUDO_USER:-${USER:-}}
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

run_hyprctl_monitors() {
  if ! command -v hyprctl >/dev/null 2>&1; then
    printf 'hyprctl not installed\n'
    return 0
  fi
  if [[ -n ${HYPRLAND_INSTANCE_SIGNATURE:-} ]]; then
    run_cap hyprctl monitors -j
    return 0
  fi
  if [[ -n $TARGET_USER && $TARGET_USER != root ]]; then
    local uid rdir sig sock
    uid=$(id -u "$TARGET_USER" 2>/dev/null || true)
    rdir="/run/user/$uid"
    if [[ -n $uid && -d $rdir/hypr ]]; then
      for sock in "$rdir"/hypr/*/.socket.sock; do
        [[ -S $sock ]] || continue
        sig=$(basename "$(dirname "$sock")")
        if (( EUID == 0 )); then
          run_cap runuser -u "$TARGET_USER" -- env XDG_RUNTIME_DIR="$rdir" HYPRLAND_INSTANCE_SIGNATURE="$sig" hyprctl monitors -j
        else
          run_cap env XDG_RUNTIME_DIR="$rdir" HYPRLAND_INSTANCE_SIGNATURE="$sig" hyprctl monitors -j
        fi
        return 0
      done
    fi
  fi
  printf '(no active Hyprland instance detected)\n'
}

{
  printf '# J714s Initramfs, Touch ID & Peripherals Verification Receipt\n\n'
  printf -- '- Generated UTC: `%s`\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  printf -- '- Kernel: `%s`\n' "$(uname -a)"
  printf -- '- Online CPUs (`nproc`): `%s`\n' "$(nproc 2>&1 || echo unknown)"

  section "Initramfs Critical Module Check (USB-C LUKS #536 & T6050 DP Gate)"
  if command -v lsinitcpio >/dev/null 2>&1 && [[ -r /boot/initramfs-linux-aurora.img ]]; then
    initrd_list=$(lsinitcpio /boot/initramfs-linux-aurora.img 2>/dev/null || true)
    builtin_file="/lib/modules/$(uname -r)/modules.builtin"
    for mod in dwc3-apple hid-apple thunderbolt_apple i2c-apple sn201202x atc-t6050-dp phy-apple-atc phy-apple-dptx apple-pmp appledrm; do
      pat=${mod//[-_]/[-_]}
      if grep -Eq "(^|/)${pat}\.ko(\.|$)" <<< "$initrd_list"; then
        printf 'PRESENT (initramfs): %s\n' "$mod"
      elif [[ -r $builtin_file ]] && grep -Eq "(^|/)${pat}\.ko$" "$builtin_file"; then
        printf 'BUILT-IN (kernel):   %s\n' "$mod"
      else
        printf 'MISSING:             %s\n' "$mod"
      fi
    done
  else
    printf 'lsinitcpio or /boot/initramfs-linux-aurora.img unavailable\n'
  fi
  end_section

  section "Touch ID / SEP Biometric Contract Probe"
  run_cap ls -la /dev/sep* /usr/lib/security/pam_aurora_touchid.so /etc/omarchy-mac/touchid-on
  if command -v fprintd-list >/dev/null 2>&1 && [[ -n $TARGET_USER ]]; then
    run_cap fprintd-list "$TARGET_USER"
  fi
  if [[ -x /usr/lib/omarchy-mac/touchid-eligibility ]]; then
    run_cap /usr/lib/omarchy-mac/touchid-eligibility
  fi
  run_cap systemctl status fprintd.service omarchy-mac-touchid-activate.service --no-pager
  end_section

  section "Display, Vulkan, VA-API, Camera (isp0) & ProRes M2M"
  run_hyprctl_monitors
  if command -v vulkaninfo >/dev/null 2>&1; then
    run_cap vulkaninfo --summary
  fi
  if command -v vainfo >/dev/null 2>&1; then
    run_cap vainfo
  fi
  if command -v v4l2-ctl >/dev/null 2>&1; then
    run_cap v4l2-ctl --list-devices
  fi
  end_section

  section "USB4 / Thunderbolt, PCIe & SD Card Reader"
  if command -v lsusb >/dev/null 2>&1; then
    run_cap lsusb
  fi
  if command -v lspci >/dev/null 2>&1; then
    run_cap lspci -nn
  fi
  run_cap lsblk -o NAME,SIZE,TYPE,FSTYPE,TRAN,MODEL
  end_section

  section "Clamshell Logind Effective Config & Sleep Journal"
  run_cap systemd-analyze cat-config systemd/logind.conf
  run_cap journalctl -t aurora-m5-sleep -b --no-pager
  end_section

  section "Aurora Diagnostics, CTXR Window, Fans/Hwmon, Failed Units, Coredumps & Kernel Errors"
  dmesg 2>&1 | grep -iE 'ctxr|cpufreq|macsmc' | tail -n 30 || true
  if command -v aurora-diag >/dev/null 2>&1; then
    run_cap aurora-diag
  fi
  printf -- '--- hwmon sensors & fans ---\n'
  for hw in /sys/class/hwmon/hwmon*; do
    [[ -d $hw ]] || continue
    printf '%s (%s): ' "$(basename "$hw")" "$(cat "$hw/name" 2>/dev/null || echo '?')"
    ls "$hw"/fan* 2>/dev/null | tr '\n' ' ' || printf 'no-fan'
    printf '\n'
  done
  run_cap systemctl --failed --no-pager
  if command -v coredumpctl >/dev/null 2>&1; then
    run_cap coredumpctl list --no-pager
  fi
  dmesg -l err,crit,alert,emerg 2>&1 | tail -n 80 || true
  end_section
} > "$OUT_FILE"

printf 'Peripherals & boot verification receipt written to %s\n' "$OUT_FILE"
