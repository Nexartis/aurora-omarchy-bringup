#!/usr/bin/env bash
# Verify Apple Silicon hardware GPU (Borealis/Zink), Stage 2 trial commit status,
# committed deep sleep (s2idle [deep]), and SEP/Touch ID persistence.
# Outputs a hostname-sanitized markdown receipt.
set -euo pipefail

OUT_FILE=${OUT_FILE:-/tmp/06-gpu-sleep-touchid-receipt.md}
RUN_WORKLOAD=${RUN_WORKLOAD:-1}
mkdir -p "$(dirname "$OUT_FILE")"

dt_str() { [[ -r $1 ]] && tr -d '\0' <"$1" || printf 'unknown'; }

section() { printf '\n## %s\n\n```text\n' "$1"; }
end_section() { printf '```\n'; }

{
  printf '# Apple Silicon GPU, Stage 2, Deep Sleep & Touch ID Receipt\n\n'
  printf -- '- Generated UTC: `%s`\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  printf -- '- Model: `%s`\n' "$(dt_str /proc/device-tree/model)"
  printf -- '- Compatible: `%s`\n' "$(tr '\0' ',' </proc/device-tree/compatible 2>/dev/null | sed 's/,$//')"
  printf -- '- Kernel: `%s`\n' "$(uname -r)"
  printf -- '- Online CPUs: `%s`\n' "$(nproc)"
  printf -- '- Stage 1 / Stage 2: `%s` / `%s`\n' \
    "$(dt_str /proc/device-tree/chosen/asahi,m1n1-stage1-version)" \
    "$(dt_str /proc/device-tree/chosen/asahi,m1n1-stage2-version)"

  section "Systemd Failed Units & Stage 2 Commit Status"
  systemctl --failed --no-pager 2>&1 || true
  journalctl --no-hostname -u aurora-stage2-commit.service -b --no-pager 2>&1 | tail -n 20 || true
  end_section

  section "DRI Nodes, GPU Modules, OpenGL & Vulkan"
  ls -la /dev/dri/ 2>&1 || true
  lsmod | grep -iE '^(aurora|asahi|appledrm|apple_pmp|apple_sep|atc_|sn201202|dwc3_apple|hid_apple|thunderbolt_apple)' | sort || true
  if command -v glxinfo >/dev/null 2>&1; then
    glxinfo -B 2>&1 | grep -iE 'direct rendering|OpenGL vendor|OpenGL renderer|OpenGL version|Accelerated' || true
  fi
  if command -v vulkaninfo >/dev/null 2>&1; then
    vulkaninfo --summary 2>&1 | sed -n '/^Devices:/,$p' | grep -vi 'honeykrisp' || true
  fi
  end_section

  if (( RUN_WORKLOAD )); then
    section "Hardware GPU Workloads & Post-Workload Power/Fans"
    if command -v vkcube >/dev/null 2>&1; then
      timeout 15 vkcube --wsi wayland --c 300 2>&1 && printf 'vkcube: PASS (300 frames)\n' || printf 'vkcube: FAILED/SKIPPED\n'
    fi
    if command -v es2gears_wayland >/dev/null 2>&1; then
      timeout 4 es2gears_wayland 2>&1 || true
      printf 'es2gears_wayland: ran 4s\n'
    fi
    if command -v sensors >/dev/null 2>&1; then
      sensors 2>&1 | grep -iE 'Fan [12]|Total System Power|Heatpipe Power|macsmc_soc_die' -A 1 | head -n 20 || true
    fi
    journalctl --no-hostname -k -b --no-pager | grep -iE 'aurora .*gpu|\[drm\] Initialized aurora' | tail -n 20 || true
    end_section
  fi

  section "Deep Sleep (mem_sleep, apple-sleep & Wake Logs)"
  printf 'mem_sleep: %s\n' "$(cat /sys/power/mem_sleep 2>/dev/null || echo unreadable)"
  journalctl --no-hostname -k -b --no-pager | grep -iE 'PM: suspend|apple-sleep|back from sleep|boot object resumes|enclave is back from its sleep' | tail -n 30 || true
  journalctl --no-hostname -t aurora-m5-sleep -b --no-pager 2>&1 | tail -n 10 || true
  end_section

  section "SEP / Touch ID Diagnostics"
  for attr in profile attach sensor_attach keystore keybag os_identity restore touchid sensor sleeps sleep capture_frame_errors sensor_bringup_failures; do
    for p in /sys/devices/platform/soc*/*.sep/diag/"$attr"; do
      [[ -r $p ]] && printf '%s: %s\n' "$attr" "$(cat "$p" 2>/dev/null || echo unreadable)"
    done
  done
  if command -v fprintd-list >/dev/null 2>&1 && [[ -n ${SUDO_USER:-${USER:-}} ]]; then
    fprintd-list "${SUDO_USER:-$USER}" 2>&1 || true
  fi
  end_section
} >"$OUT_FILE"

printf 'Wrote receipt -> %s\n' "$OUT_FILE"
