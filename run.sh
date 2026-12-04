#!/usr/bin/env bash
# Dual-mode menu-driven TUI & CLI runner for Apple Silicon Aurora ALARM -> Omarchy bring-up
# and hardware verification.
#
# - Interactive TTY with no args: opens the live status & guided workflow menu.
# - With subcommand: runs deterministically for agents, SSH, or scripting.
# - Zero external dependencies (pure Bash 5 + standard Linux base tools).
set -euo pipefail

BRIDGE_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
LOG_DIR="$BRIDGE_DIR/inbox-mac/logs"
RECEIPT_DIR="$BRIDGE_DIR/inbox-mac"

# ---------------------------------------------------------------------------
# Terminal formatting (degrades cleanly when piped or NO_COLOR is set)
# ---------------------------------------------------------------------------
if [[ -t 1 && -z ${NO_COLOR:-} ]]; then
  C_RESET=$'\033[0m'
  C_BOLD=$'\033[1m'
  C_DIM=$'\033[2m'
  C_RED=$'\033[31m'
  C_GREEN=$'\033[32m'
  C_YELLOW=$'\033[33m'
  C_BLUE=$'\033[34m'
  C_CYAN=$'\033[36m'
else
  C_RESET="" C_BOLD="" C_DIM="" C_RED="" C_GREEN="" C_YELLOW="" C_BLUE="" C_CYAN=""
fi

# ---------------------------------------------------------------------------
# Hardware auto-detection & optional board profile loading
# ---------------------------------------------------------------------------
BOARD_NAME=""
BOARD_MODEL_ID=""
EXPECTED_CPUS=0
EXPECTED_WIFI_HINT="centauri|brcmfmac"
EXPECTED_SPEAKER_ID=""
EXPECTED_MIC_CHANNELS=0
EXPECTED_EARLY_KMS_MODS=""
PROFILE_MATCHED="auto-discovery"

DT_MODEL="unknown"
DT_COMPAT="unknown"

detect_hardware() {
  if [[ -r /proc/device-tree/model ]]; then
    DT_MODEL=$(tr -d '\0' < /proc/device-tree/model 2>/dev/null || echo "unknown")
  fi
  if [[ -r /proc/device-tree/compatible ]]; then
    DT_COMPAT=$(tr '\0' ',' < /proc/device-tree/compatible 2>/dev/null | sed 's/,$//' || echo "unknown")
  fi

  local prof match
  if [[ -d $BRIDGE_DIR/profiles ]]; then
    for prof in "$BRIDGE_DIR"/profiles/*.conf; do
      [[ -f $prof ]] || continue
      match=$(grep -E '^DT_COMPAT_MATCH=' "$prof" | head -n1 | cut -d= -f2- | tr -d '"' || true)
      if [[ -n $match && $DT_COMPAT == *"$match"* ]]; then
        # shellcheck source=/dev/null
        source "$prof"
        PROFILE_MATCHED=$(basename "$prof" .conf)
        break
      fi
    done
  fi

  # Fallback CPU count discovery when no profile sets EXPECTED_CPUS
  if [[ ${EXPECTED_CPUS:-0} -eq 0 ]]; then
    if [[ -d /proc/device-tree/cpus ]]; then
      local dt_cpus=0 c
      for c in /proc/device-tree/cpus/cpu@*; do
        [[ -d $c ]] && dt_cpus=$((dt_cpus + 1))
      done
      EXPECTED_CPUS=$dt_cpus
    fi
    if [[ ${EXPECTED_CPUS:-0} -eq 0 ]] && command -v nproc >/dev/null 2>&1; then
      EXPECTED_CPUS=$(nproc --all 2>/dev/null || nproc 2>/dev/null || echo 0)
    fi
  fi
}

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------
usage() {
  cat <<'EOF'
=== Apple Silicon / Omarchy Bring-Up & Hardware Verification CLI ===

Usage:
  sudo /mnt/bridge/run.sh              Launch interactive menu-driven TUI (recommended)
  sudo /mnt/bridge/run.sh <command>    Run a specific step directly

Core Bring-Up Flow (in order):
  menu         Open the interactive status & bring-up menu
  verify       Verify SHA-256 checksums of all staged files on /mnt/bridge
  triage       Run 1-screen live PASS/WARN/FAIL hardware health check (00-live-triage.md)
  wifi         Inspect Wi-Fi status or run guided Wi-Fi connect (nmcli/nmtui/iwctl)
  baseline     Step 1: Collect bare-metal Aurora ALARM baseline (01-alarm-baseline.md)
  layer        Step 2: Layer signed Omarchy 4.6 safely (02-omarchy-layering.md) -> reboot
  limine       Step 3: Safe Limine UKI takeover (03-limine-takeover.md) -> bless & reboot
  bless        Run interactive 'aurora-bless' to set default boot OS
  audio        Step 4a: Collect audio/UCM2/amp-fault baseline (04a-audio-baseline.md)
  mic          Step 4b: Stop PipeWire, record 10s quiet + 20s speech 3-ch mic (04b-mic-3ch.md)
  audio-post   Step 4c: Post-AID40-ladder amp fault check (04c-aid40-post-ladder.md)
  peripherals  Step 5: Collect initramfs, Touch ID, GPU/media, USB4/SD receipt (05-boot-and-peripherals.md)

Diagnostics & Safe Return to macOS:
  sos          Emergency diagnostic bundle -> inbox-mac/99-sos-diag.md (run if ANYTHING fails)
  status       List all receipts and logs currently saved in /mnt/bridge/inbox-mac/
  done         Flush buffers (sync) and cleanly unmount /mnt/bridge before rebooting to macOS

Full runbook:      /mnt/bridge/inbox-omarchy/001-j714s-bringup-instructions.md
Quick cheat sheet: cat /mnt/bridge/QUICKSTART.txt
EOF
}

require_root() {
  [[ $(id -u) == 0 ]] || {
    echo "Please run with sudo: sudo $0 $CMD" >&2
    exit 1
  }
}

as_root() {
  if [[ $(id -u) == 0 ]]; then
    "$@"
  else
    sudo "$@"
  fi
}

pause_prompt() {
  if [[ -t 0 ]]; then
    printf '\n%sPress Enter to return to menu...%s' "$C_DIM" "$C_RESET"
    read -r _ || true
  fi
}

# Run a command while teeing full stdout/stderr to inbox-mac/logs/ and syncing afterward.
run_logged() {
  local label=$1
  shift
  mkdir -p "$LOG_DIR"
  local ts log_file rc=0
  ts=$(date -u +%Y%m%dT%H%M%SZ)
  log_file="$LOG_DIR/${ts}-${label}.log"

  printf '%s>>> Running [%s] (logging to %s)%s\n\n' "$C_CYAN" "$label" "$log_file" "$C_RESET"
  "$@" 2>&1 | tee "$log_file" || rc=$?
  sync 2>/dev/null || true

  printf '\n'
  if [[ $rc -eq 0 ]]; then
    printf '%s[OK]%s %s finished cleanly. Log: %s\n' "$C_GREEN" "$C_RESET" "$label" "$log_file"
  else
    printf '%s[FAILED: exit %d]%s %s failed. Full log saved to: %s\n' "$C_RED" "$rc" "$C_RESET" "$label" "$log_file"
    printf '%sTip:%s Run [S] SOS Diagnostic Bundle before returning to macOS so nothing is missed.\n' "$C_YELLOW" "$C_RESET"
  fi
  return "$rc"
}

detect_wifi_iface() {
  local p
  for p in /sys/class/net/*/wireless; do
    if [[ -d $p ]]; then
      basename "$(dirname "$p")"
      return 0
    fi
  done
  echo "wlan0"
}

detect_owner_user() {
  if [[ -n ${OWNER_USER:-} && $OWNER_USER != root ]]; then
    echo "$OWNER_USER"
    return 0
  fi
  if [[ -n ${SUDO_USER:-} && $SUDO_USER != root ]]; then
    echo "$SUDO_USER"
    return 0
  fi
  # Fallback for direct root TTY login: detect sole regular user (UID 1000..59999)
  local users=() u
  while IFS= read -r u; do
    [[ -n $u ]] && users+=("$u")
  done < <(awk -F: '$3 >= 1000 && $3 < 60000 && $7 !~ /(nologin|false)$/ {print $1}' /etc/passwd 2>/dev/null || true)
  if [[ ${#users[@]} -eq 1 ]]; then
    echo "${users[0]}"
  fi
}

# ---------------------------------------------------------------------------
# Fast live probes (used by both the menu banner and triage)
# ---------------------------------------------------------------------------
get_online_cpus() {
  if command -v nproc >/dev/null 2>&1; then
    nproc 2>/dev/null || echo "?"
  else
    echo "?"
  fi
}

get_net_summary() {
  if ! command -v ip >/dev/null 2>&1; then
    echo "offline (no ip tool)"
    return
  fi
  local line iface ipaddr
  line=$(ip -brief -4 addr show scope global 2>/dev/null | head -n1 || true)
  if [[ -n $line ]]; then
    iface=$(awk '{print $1}' <<< "$line")
    ipaddr=$(awk '{print $3}' <<< "$line")
    echo "ONLINE ($iface $ipaddr)"
  else
    echo "OFFLINE"
  fi
}

get_net_daemon() {
  if command -v systemctl >/dev/null 2>&1; then
    if systemctl is-active --quiet NetworkManager 2>/dev/null; then
      echo "NetworkManager"
      return
    elif systemctl is-active --quiet iwd 2>/dev/null; then
      echo "iwd"
      return
    elif systemctl is-active --quiet systemd-networkd 2>/dev/null; then
      echo "systemd-networkd"
      return
    fi
  fi
  echo "none"
}

get_os_stage() {
  local has_omarchy=0 has_limine=0 limine_efi=0
  [[ -d /usr/share/omarchy ]] && has_omarchy=1
  [[ -e /var/lib/omarchy/limine.enabled ]] && has_limine=1
  if [[ -r /boot/efi/limine.conf ]] && grep -qE '^[[:space:]]*protocol:[[:space:]]*efi' /boot/efi/limine.conf 2>/dev/null; then
    limine_efi=1
  fi

  if [[ $has_limine -eq 1 && $limine_efi -eq 1 ]]; then
    echo "Omarchy + Limine UKI (protocol: efi)"
  elif [[ $has_limine -eq 1 ]]; then
    echo "Omarchy + Limine enabled (CHECK limine.conf!)"
  elif [[ $has_omarchy -eq 1 ]]; then
    echo "Omarchy Layered (pre-Limine takeover)"
  else
    echo "Aurora ALARM Base (pre-Omarchy)"
  fi
}

count_receipts() {
  local n=0 f
  if [[ -d $RECEIPT_DIR ]]; then
    for f in "$RECEIPT_DIR"/*.md; do
      [[ -f $f ]] && n=$((n + 1))
    done
  fi
  echo "$n"
}

# ---------------------------------------------------------------------------
# Live 1-screen PASS/WARN/FAIL hardware triage (saves 00-live-triage.md)
# ---------------------------------------------------------------------------
run_triage() {
  detect_hardware
  mkdir -p "$RECEIPT_DIR"
  local out="$RECEIPT_DIR/00-live-triage.md"
  local md_rows=""
  local pass_cnt=0 warn_cnt=0 fail_cnt=0

  record_check() {
    local status=$1 subsys=$2 detail=$3 color
    case "$status" in
      PASS) color=$C_GREEN; pass_cnt=$((pass_cnt + 1)) ;;
      WARN) color=$C_YELLOW; warn_cnt=$((warn_cnt + 1)) ;;
      FAIL) color=$C_RED; fail_cnt=$((fail_cnt + 1)) ;;
      *)    color=$C_CYAN ;;
    esac
    printf '  %s[%-4s]%s %-18s %s\n' "$color" "$status" "$C_RESET" "$subsys" "$detail"
    local md_detail=${detail//|/\\|}
    md_rows+=$'| **'"$status"$'** | '"$subsys"$' | '"$md_detail"$' |\n'
  }

  printf '\n%s=== Live Hardware Triage (%s / profile: %s) ===%s\n\n' \
    "$C_BOLD" "$DT_MODEL" "$PROFILE_MATCHED" "$C_RESET"

  # 1. CPU & CTXR Window
  local cpus ctxr_hit=""
  cpus=$(get_online_cpus)
  if dmesg >/dev/null 2>&1; then
    ctxr_hit=$(dmesg 2>/dev/null | grep -iE 'ctxr|exec window' | tail -n1 || true)
  fi
  if [[ $cpus =~ ^[0-9]+$ && $EXPECTED_CPUS -gt 0 ]]; then
    if [[ $cpus -ge $EXPECTED_CPUS ]]; then
      record_check PASS "CPU / CTXR" "$cpus/$EXPECTED_CPUS CPUs online${ctxr_hit:+ | CTXR OK}"
    elif [[ $cpus -eq 1 ]]; then
      record_check WARN "CPU / CTXR" "1/$EXPECTED_CPUS CPUs online (CTXR #539 — expected before Limine UKI protocol:efi)"
    else
      record_check WARN "CPU / CTXR" "$cpus/$EXPECTED_CPUS CPUs online (partial bring-up)"
    fi
  else
    record_check INFO "CPU / CTXR" "$cpus CPUs online (expected unknown)"
  fi

  # 2. Network & Wi-Fi / Centauri
  local net_sum net_daemon wifi_iface wifi_err=""
  net_sum=$(get_net_summary)
  net_daemon=$(get_net_daemon)
  wifi_iface=$(detect_wifi_iface)
  if dmesg >/dev/null 2>&1; then
    wifi_err=$(dmesg 2>/dev/null | grep -iE "($EXPECTED_WIFI_HINT).*?(err|fail|timeout|missing)" | tail -n1 || true)
  fi
  if [[ $net_sum == ONLINE* ]]; then
    local inet="no DNS/ping test"
    if command -v ping >/dev/null 2>&1 && ping -c1 -W2 1.1.1.1 >/dev/null 2>&1; then
      inet="internet reachable"
      record_check PASS "Network / Wi-Fi" "$net_sum via $net_daemon ($inet)"
    else
      record_check WARN "Network / Wi-Fi" "$net_sum via $net_daemon (ping 1.1.1.1 failed — check DNS/gateway)"
    fi
  else
    local rf_blocked=""
    if command -v rfkill >/dev/null 2>&1 && rfkill list wifi 2>/dev/null | grep -qi 'yes'; then
      rf_blocked=" | rfkill BLOCKED"
    fi
    record_check WARN "Network / Wi-Fi" "OFFLINE (iface=$wifi_iface, daemon=$net_daemon$rf_blocked)${wifi_err:+ | dmesg err}"
  fi

  # 3. Bootloader & ESP
  local stage esp_free="" stage2_trial=""
  stage=$(get_os_stage)
  if [[ -e /boot/efi/m1n1/boot-ctxr.bin.next || -e /boot/efi/m1n1/boot.bin.next ]]; then
    stage2_trial=" | Stage 2 trial pending (press M->2 to commit #541)"
  fi
  if mountpoint -q /boot/efi 2>/dev/null; then
    esp_free=$(df -h /boot/efi 2>/dev/null | awk 'NR==2{print $4" free"}')
    if [[ -r /boot/efi/limine.conf ]]; then
      if grep -qE '^[[:space:]]*protocol:[[:space:]]*efi' /boot/efi/limine.conf 2>/dev/null; then
        record_check PASS "Boot / ESP" "$stage | /boot/efi mounted ($esp_free)$stage2_trial"
      else
        record_check WARN "Boot / ESP" "$stage | limine.conf lacks 'protocol: efi' ($esp_free)$stage2_trial"
      fi
    else
      record_check INFO "Boot / ESP" "$stage | /boot/efi mounted ($esp_free)$stage2_trial"
    fi
  else
    record_check FAIL "Boot / ESP" "/boot/efi is NOT mounted!"
  fi

  # 4. Audio & Speaker Safety (speakerguardd + amp faults across all ALSA cards)
  local sg_state="missing" cards="none"
  if command -v systemctl >/dev/null 2>&1; then
    sg_state=$(systemctl is-active speakerguardd-v2.service 2>/dev/null || true)
    sg_state=${sg_state:-inactive}
  fi
  if command -v aplay >/dev/null 2>&1; then
    cards=$(aplay -l 2>/dev/null | grep -c '^card ' || true)
  fi
  local fault_bad=0 fault_seen=0 spk_card=""
  if command -v amixer >/dev/null 2>&1; then
    local card_ids=() idf cid ctl val
    for idf in /proc/asound/card*/id; do
      [[ -r $idf ]] || continue
      cid=$(tr -d '\n' < "$idf" 2>/dev/null || true)
      [[ -n $cid ]] && card_ids+=("$cid")
    done
    if [[ ${#card_ids[@]} -eq 0 ]]; then
      card_ids=(0 1)
    fi
    for cid in "${card_ids[@]}"; do
      while IFS= read -r ctl; do
        [[ -n $ctl ]] || continue
        spk_card=$cid
        val=$(amixer -c "$cid" cget "$ctl" 2>/dev/null | awk -F= '/: values=/{print $2; exit}' || true)
        if [[ -n $val ]]; then
          fault_seen=$((fault_seen + 1))
          if [[ ! $val =~ ^0(,0)*$ ]]; then
            fault_bad=$((fault_bad + 1))
          fi
        fi
      done < <(amixer -c "$cid" controls 2>/dev/null | grep -i 'Amp Fault Status' || true)
    done
  fi
  local audio_targets=""
  [[ -n $EXPECTED_SPEAKER_ID ]] && audio_targets+=" | target_spk=$EXPECTED_SPEAKER_ID"
  [[ ${EXPECTED_MIC_CHANNELS:-0} -gt 0 ]] && audio_targets+=" | target_mic=${EXPECTED_MIC_CHANNELS}ch"
  if [[ $fault_bad -gt 0 ]]; then
    record_check FAIL "Audio / Safety" "NON-ZERO AMP FAULT ($fault_bad/$fault_seen on ${spk_card:-?})! speakerguardd-v2=$sg_state — DO NOT PLAY SPEAKERS"
  elif [[ $sg_state == active ]]; then
    record_check PASS "Audio / Safety" "speakerguardd-v2=active | ALSA cards=$cards | amp faults=0 ($fault_seen ctls on ${spk_card:-?})$audio_targets"
  elif [[ $fault_seen -gt 0 ]]; then
    record_check WARN "Audio / Safety" "speakerguardd-v2=$sg_state (kernel limit) | ALSA cards=$cards | amp faults=0 ($fault_seen ctls on $spk_card)$audio_targets"
  else
    record_check WARN "Audio / Safety" "speakerguardd-v2=$sg_state | ALSA cards=$cards | amp faults checked=0$audio_targets"
  fi

  # 5. Display / GPU / Early-KMS
  local dri_cards=0 mod loaded_mods="" builtin_mods="" missing_mods="" builtin_file=""
  builtin_file="/lib/modules/$(uname -r)/modules.builtin"
  for mod in /dev/dri/card*; do
    [[ -e $mod ]] && dri_cards=$((dri_cards + 1))
  done
  if [[ -r /proc/modules ]]; then
    for mod in appledrm asahi $EXPECTED_EARLY_KMS_MODS; do
      local pat=${mod//[-_]/[-_]}
      if grep -qE "^${pat}[[:space:]]" /proc/modules 2>/dev/null; then
        loaded_mods+="$mod "
      elif [[ -r $builtin_file ]] && grep -qE "(^|/)${pat}\.ko$" "$builtin_file" 2>/dev/null; then
        builtin_mods+="$mod "
      else
        missing_mods+="$mod "
      fi
    done
  fi
  if [[ $dri_cards -gt 0 ]]; then
    record_check PASS "Display / GPU" "$dri_cards DRI card(s) | loaded: ${loaded_mods:-none}${builtin_mods:+ | built-in: $builtin_mods}${missing_mods:+ | unloaded: $missing_mods}"
  else
    record_check WARN "Display / GPU" "No /dev/dri/card* yet | loaded: ${loaded_mods:-none}"
  fi

  # 6. Peripherals (Touch ID / USB4 / SD)
  local sep_ok="no" tb_cnt=0 fprint_st="not-installed"
  if [[ -e /dev/sep-bio || -e /dev/sep-key ]] || ls /dev/apple-sep* >/dev/null 2>&1 || { dmesg >/dev/null 2>&1 && dmesg 2>/dev/null | grep -qi 'apple_sep'; }; then
    sep_ok="present (/dev/sep-bio)"
  fi
  if [[ -d /sys/bus/thunderbolt/devices ]]; then
    tb_cnt=$(find /sys/bus/thunderbolt/devices -mindepth 1 -maxdepth 1 2>/dev/null | wc -l | tr -d ' ')
  fi
  if command -v fprintd-list >/dev/null 2>&1; then
    fprint_st="installed"
  fi
  record_check INFO "Peripherals" "SEP=$sep_ok | fprintd=$fprint_st | thunderbolt_devs=$tb_cnt"

  # 7. Systemd Failed Units & Bridge Health
  local failed_cnt=0 brg_free="" fstab_dups=0
  if command -v systemctl >/dev/null 2>&1; then
    failed_cnt=$(systemctl --failed --no-legend --plain 2>/dev/null | awk 'NF{c++} END{print c+0}')
  fi
  if [[ -r /etc/fstab ]]; then
    fstab_dups=$(grep -cE '^[[:space:]]*[^#].*[[:space:]]/mnt/bridge([[:space:]]|$)' /etc/fstab 2>/dev/null || true)
  fi
  brg_free=$(df -h "$BRIDGE_DIR" 2>/dev/null | awk 'NR==2{print $4" free"}')
  if [[ $failed_cnt -eq 0 && -w $RECEIPT_DIR && ${fstab_dups:-0} -le 1 ]]; then
    record_check PASS "Systemd / Bridge" "0 failed units | bridge writable ($brg_free) | $(count_receipts) receipts"
  elif [[ ${fstab_dups:-0} -gt 1 ]]; then
    record_check WARN "Systemd / Bridge" "$failed_cnt failed units | duplicate /mnt/bridge entries ($fstab_dups) in /etc/fstab | bridge ($brg_free)"
  else
    record_check WARN "Systemd / Bridge" "$failed_cnt failed systemd unit(s) | bridge=$BRIDGE_DIR ($brg_free)"
  fi

  printf '\n  Summary: %s%d PASS%s | %s%d WARN%s | %s%d FAIL%s\n' \
    "$C_GREEN" "$pass_cnt" "$C_RESET" "$C_YELLOW" "$warn_cnt" "$C_RESET" "$C_RED" "$fail_cnt" "$C_RESET"

  # Save sanitized triage receipt to inbox-mac/00-live-triage.md
  {
    printf '# Live Hardware Triage Report\n\n'
    printf -- '- UTC: `%s`\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    printf -- '- Device-Tree Model: `%s`\n' "$DT_MODEL"
    printf -- '- Device-Tree Compatible: `%s`\n' "$DT_COMPAT"
    printf -- '- Matched Profile: `%s`\n' "$PROFILE_MATCHED"
    printf -- '- Kernel: `%s`\n' "$(uname -a)"
    printf -- '- Summary: `%d PASS / %d WARN / %d FAIL`\n\n' "$pass_cnt" "$warn_cnt" "$fail_cnt"
    printf '| Status | Subsystem | Details |\n'
    printf '|---|---|---|\n'
    printf '%s\n' "$md_rows"
  } > "$out"
  sync 2>/dev/null || true
  printf '  %sSaved triage receipt -> %s%s\n' "$C_DIM" "$out" "$C_RESET"
}

# ---------------------------------------------------------------------------
# Guided Wi-Fi helper (works interactively or as CLI status command)
# ---------------------------------------------------------------------------
run_wifi_status() {
  echo "=== Network Interfaces ==="
  ip -brief addr 2>&1 || true
  echo "=== rfkill ==="
  rfkill list 2>&1 || true
  local daemon
  daemon=$(get_net_daemon)
  echo "=== Active Network Daemon: $daemon ==="
  case "$daemon" in
    NetworkManager)
      nmcli device status 2>&1 || true
      echo ""
      echo "Connect commands:  nmtui   OR   nmcli device wifi connect \"YOUR_SSID\" --ask"
      ;;
    iwd)
      iwctl station list 2>&1 || true
      echo ""
      echo "Connect command:   iwctl station $(detect_wifi_iface) connect \"YOUR_SSID\""
      ;;
    *)
      echo "Neither NetworkManager nor iwd is active. Run: sudo $0 sos"
      ;;
  esac
}

run_wifi_interactive() {
  while true; do
    clear 2>/dev/null || true
    printf '%s=== Guided Wi-Fi Setup ===%s\n\n' "$C_BOLD" "$C_RESET"
    run_wifi_status
    local daemon iface
    daemon=$(get_net_daemon)
    iface=$(detect_wifi_iface)

    printf '\nOptions:\n'
    if command -v rfkill >/dev/null 2>&1 && rfkill list wifi 2>/dev/null | grep -qi 'yes'; then
      printf '  %s[U]%s Unblock Wi-Fi (rfkill unblock wifi)\n' "$C_YELLOW" "$C_RESET"
    fi
    if [[ $daemon == NetworkManager ]]; then
      printf '  [1] Launch nmtui (visual Wi-Fi menu)\n'
      printf '  [2] Scan nearby Wi-Fi networks (nmcli)\n'
      printf '  [3] Connect by SSID + password (nmcli)\n'
    elif [[ $daemon == iwd ]]; then
      printf '  [1] Scan & list nearby Wi-Fi networks (iwctl)\n'
      printf '  [2] Connect by SSID + password (iwctl)\n'
    fi
    printf '  [T] Test internet connectivity (ping + DNS)\n'
    printf '  [0] Back to main menu\n\n'
    printf 'Choose: '
    local ch=""
    read -r ch || break
    case "${ch,,}" in
      u)
        as_root rfkill unblock wifi || true
        pause_prompt
        ;;
      1)
        if [[ $daemon == NetworkManager ]] && command -v nmtui >/dev/null 2>&1; then
          nmtui || true
        elif [[ $daemon == iwd ]]; then
          as_root iwctl station "$iface" scan || true
          sleep 2
          iwctl station "$iface" get-networks || true
          pause_prompt
        else
          echo "nmtui/iwctl not available."
          pause_prompt
        fi
        ;;
      2)
        if [[ $daemon == NetworkManager ]]; then
          nmcli device wifi rescan 2>/dev/null || true
          sleep 2
          nmcli device wifi list || true
          pause_prompt
        elif [[ $daemon == iwd ]]; then
          local ssid=""
          printf 'SSID: '
          read -r ssid || true
          if [[ -n $ssid ]]; then
            as_root iwctl station "$iface" connect "$ssid" || true
          fi
          pause_prompt
        fi
        ;;
      3)
        if [[ $daemon == NetworkManager ]]; then
          local ssid=""
          printf 'SSID: '
          read -r ssid || true
          if [[ -n $ssid ]]; then
            as_root nmcli device wifi connect "$ssid" --ask || true
          fi
          pause_prompt
        fi
        ;;
      t)
        printf '\nTesting 1.1.1.1...\n'
        ping -c 2 -W 3 1.1.1.1 || true
        printf '\nTesting DNS (archlinuxarm.org)...\n'
        getent hosts archlinuxarm.org || true
        pause_prompt
        ;;
      0|q|"")
        break
        ;;
    esac
  done
}

# ---------------------------------------------------------------------------
# Emergency SOS diagnostic bundle
# ---------------------------------------------------------------------------
run_sos() {
  require_root
  local out="$RECEIPT_DIR/99-sos-diag.md"
  mkdir -p "$RECEIPT_DIR"
  {
    printf '# J714s Emergency / SOS Diagnostics\n\n'
    printf -- '- UTC: `%s`\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    printf -- '- Kernel: `%s`\n' "$(uname -a)"
    printf -- '- Online CPUs (nproc): `%s`\n\n' "$(nproc 2>&1 || echo unknown)"
    local label_cmd title body
    for label_cmd in \
      "Failed Units::systemctl --failed --no-pager" \
      "Network & Wi-Fi::ip -brief addr; echo ---; rfkill list 2>&1 || true; echo ---; nmcli device status 2>&1 || true; echo ---; iwctl station list 2>&1 || true" \
      "Block Devices & Mounts::lsblk -f; echo ---; findmnt -o TARGET,SOURCE,FSTYPE,OPTIONS" \
      "ESP & Limine::ls -la /boot/efi /boot/efi/EFI/BOOT /boot/efi/EFI/Linux /boot/efi/m1n1 /boot/efi/Aurora/limine 2>&1 || true; echo ---; cat /boot/efi/limine.conf 2>&1 || true" \
      "Kernel Errors (dmesg)::dmesg -l err,crit,alert,emerg 2>&1 | tail -n 100" \
      "CTXR / Centauri / Audio dmesg::dmesg 2>&1 | grep -iE 'ctxr|centauri|j714|speakerguard|macaudio|appledrm|atc|sep' | tail -n 100" \
      "Current Boot Journal Errors::journalctl -b -p err --no-pager | tail -n 100" \
      "Recent Pacman Log::tail -n 60 /var/log/pacman.log 2>&1 || true" \
      "Aurora Diag::command -v aurora-diag >/dev/null 2>&1 && aurora-diag 2>&1 || echo '(aurora-diag not installed)'" \
      "Installed Aurora/Omarchy Packages::pacman -Q 2>&1 | grep -iE 'aurora|omarchy|linux|limine|mesa|speakerguard|alsa|fprint' || true"; do
      title=${label_cmd%%::*}
      body=${label_cmd#*::}
      printf '## %s\n\n```text\n' "$title"
      bash -c "$body" 2>&1 || true
      printf '```\n\n'
    done
  } > "$out"
  sync 2>/dev/null || true
  printf '%sSOS diagnostic bundle saved to %s (safe to boot back to macOS)%s\n' "$C_GREEN" "$out" "$C_RESET"
}

# ---------------------------------------------------------------------------
# Core step runners (reused by both CLI mode and interactive menu mode)
# ---------------------------------------------------------------------------
do_mic_capture() {
  require_root
  local owner uid="" rc=0
  owner=$(detect_owner_user || true)
  if [[ -n $owner && $owner != root ]]; then
    uid=$(id -u "$owner" 2>/dev/null || true)
  fi
  if [[ -n $owner && -n $uid && -d /run/user/$uid ]]; then
    runuser -u "$owner" -- env XDG_RUNTIME_DIR="/run/user/$uid" \
      systemctl --user stop pipewire.socket pipewire pipewire-pulse wireplumber 2>/dev/null || true
  fi
  env BRIDGE_DIR="$BRIDGE_DIR" RECORD_MIC=1 OUT_FILE="$RECEIPT_DIR/04b-mic-3ch.md" \
    bash "$BRIDGE_DIR/scripts/04-verify-audio-and-mic.sh" "$@" || rc=$?
  if [[ -n $owner && -n $uid && -d /run/user/$uid ]]; then
    runuser -u "$owner" -- env XDG_RUNTIME_DIR="/run/user/$uid" \
      systemctl --user start pipewire.socket pipewire pipewire-pulse wireplumber 2>/dev/null || true
  fi
  return "$rc"
}

do_finish_and_unmount() {
  local want_poweroff=${1:-no}
  require_root
  printf 'Receipts ready in %s:\n' "$RECEIPT_DIR"
  ls -lh "$RECEIPT_DIR" 2>/dev/null || echo "(empty)"
  sync
  cd /
  if [[ $want_poweroff == ask && -t 0 ]]; then
    local ans=""
    printf '\nPower off right now after unmounting so you can hold Power to pick macOS? [y/N]: '
    read -r ans || true
    if [[ ${ans,,} == y || ${ans,,} == yes ]]; then
      want_poweroff=yes
    else
      want_poweroff=no
    fi
  fi
  exec /usr/bin/env bash -c '
    want_poweroff=$1
    if mountpoint -q /mnt/bridge 2>/dev/null; then
      if umount /mnt/bridge 2>/dev/null; then
        echo "Synced and unmounted /mnt/bridge cleanly."
      else
        echo "Synced /mnt/bridge cleanly (still held by parent shell — systemd unmounts cleanly on poweroff)."
      fi
    else
      echo "Synced. /mnt/bridge is not mounted."
    fi
    if [[ $want_poweroff == yes ]]; then
      echo "Powering off in 2s... (Wait 5s after screen goes dark, then hold Power/Touch ID -> macOS)"
      sleep 2
      exec systemctl poweroff
    else
      echo "When ready to return to macOS: sudo systemctl poweroff (wait 5s, hold Power/Touch ID -> macOS)"
    fi
  ' _ "$want_poweroff"
}

view_receipts_and_logs() {
  local files=() f idx ch pager="cat"
  if command -v less >/dev/null 2>&1; then
    pager="less -R"
  elif command -v more >/dev/null 2>&1; then
    pager="more"
  fi

  while true; do
    clear 2>/dev/null || true
    files=()
    printf '%s=== Saved Receipts & Command Logs ===%s\n\n' "$C_BOLD" "$C_RESET"
    if [[ -d $RECEIPT_DIR ]]; then
      for f in "$RECEIPT_DIR"/*.md "$LOG_DIR"/*.log; do
        [[ -f $f ]] && files+=("$f")
      done
    fi
    if [[ ${#files[@]} -eq 0 ]]; then
      echo "  (No receipts or logs saved yet.)"
      pause_prompt
      return
    fi
    idx=1
    for f in "${files[@]}"; do
      printf '  [%2d] %s (%s)\n' "$idx" "${f#"$BRIDGE_DIR/"}" "$(du -h "$f" 2>/dev/null | awk '{print $1}')"
      idx=$((idx + 1))
    done
    printf '\n  [0] Back to main menu\n\nSelect file number to view: '
    ch=""
    read -r ch || break
    if [[ $ch == 0 || $ch == q || -z $ch ]]; then
      break
    elif [[ $ch =~ ^[0-9]+$ && $ch -ge 1 && $ch -le ${#files[@]} ]]; then
      # shellcheck disable=SC2086
      $pager "${files[$((ch - 1))]}" || true
    fi
  done
}

# ---------------------------------------------------------------------------
# Maintenance, Post-Boot Fixes & Hardware Extras Submenu
# ---------------------------------------------------------------------------
run_maintenance_menu() {
  local owner
  owner=$(detect_owner_user || true)
  while true; do
    clear 2>/dev/null || true
    printf '%s=== Maintenance, Post-Boot Fixes & Hardware Extras ===%s\n\n' "$C_BOLD" "$C_RESET"
    printf '  [1] Clean duplicate /mnt/bridge in /etc/fstab & unpin Wi-Fi interface names\n'
    printf '  [2] Commit pending Stage 2 trial (aurora-stage2-commit — alarm-aurora#541)\n'
    printf '  [3] Test / Revert Patch 05a (AppleJ714HPAI 3-ch Mic UCM2 profile) live\n'
    printf '  [4] Enroll Touch ID fingerprint (fprintd-enroll for %s)\n' "${owner:-owner}"
    printf '  [5] Inspect / Toggle NetworkManager Wi-Fi backend (iwd <-> wpa_supplicant)\n'
    printf '  [6] Inspect boot errors (journalctl -b -p err) & aurora-diag\n'
    printf '  [7] Preview / Clean macOS ._ AppleDouble files on /boot/efi\n'
    printf '  [8] Enable limine-snapper-sync (Btrfs snapshot boot menu) & reset snapper-cleanup\n'
    printf '  [0] Back to main menu\n\n'
    printf 'Select option: '
    local ch=""
    read -r ch || break
    printf '\n'
    case "${ch,,}" in
      1)
        as_root bash -euo pipefail -c '
          if [[ -r /etc/fstab ]] && (( $(grep -cE "^[[:space:]]*[^#].*[[:space:]]/mnt/bridge([[:space:]]|$)" /etc/fstab || true) > 1 )); then
            awk "!((\$0 ~ /^[[:space:]]*[^#].*[[:space:]]\\/mnt\\/bridge([[:space:]]|\$)/) && seen_bridge++)" /etc/fstab > /etc/fstab.dedupe
            chmod --reference=/etc/fstab /etc/fstab.dedupe
            mv /etc/fstab.dedupe /etc/fstab
            systemctl daemon-reload
            echo "Fixed: deduplicated /mnt/bridge entries in /etc/fstab."
          else
            echo "OK: /etc/fstab has no duplicate /mnt/bridge entries."
          fi
          if command -v nmcli >/dev/null 2>&1; then
            changed=0
            while IFS=: read -r uuid type; do
              [[ $type == 802-11-wireless && -n $uuid ]] || continue
              ifname=$(nmcli -g connection.interface-name connection show uuid "$uuid" 2>/dev/null || true)
              if [[ -n $ifname ]]; then
                nmcli connection modify uuid "$uuid" connection.interface-name "" || true
                echo "Unpinned Wi-Fi profile $uuid from $ifname (survives wlp1s0f0 -> wlan0 rename)."
                changed=$((changed + 1))
              fi
            done < <(nmcli -t -f UUID,TYPE connection show 2>/dev/null || true)
            (( changed > 0 )) || echo "OK: all saved Wi-Fi profiles are already interface-independent."
          fi
        ' || true
        pause_prompt
        ;;
      2)
        as_root bash -c '
          echo "=== Pending Stage 2 trial files ==="
          ls -la /boot/efi/m1n1/boot*.next 2>&1 || echo "(none)"
          echo "=== aurora-stage2-commit status ==="
          systemctl status aurora-stage2-commit.service --no-pager 2>&1 || true
          if ls /boot/efi/m1n1/boot*.next >/dev/null 2>&1; then
            echo "Restarting aurora-stage2-commit.service..."
            systemctl restart aurora-stage2-commit.service 2>&1 || true
            journalctl -b -u aurora-stage2-commit.service --no-pager | tail -n 15
          fi
        ' || true
        pause_prompt
        ;;
      3)
        local ucm_target="/usr/share/alsa/ucm2/conf.d/aop_audio/MacBook Pro J714 High-Power Audio Interface.conf"
        printf 'Current hw:AppleJ714HPAI UCM2 status:\n'
        alsaucm -c hw:AppleJ714HPAI list _verbs 2>&1 || true
        printf '\n'
        if [[ -f $ucm_target ]]; then
          printf 'File exists: %s\n' "$ucm_target"
          printf 'Remove this test file (revert to stock)? [y/N]: '
          local r_ucm=""
          read -r r_ucm || true
          if [[ ${r_ucm,,} == y || ${r_ucm,,} == yes ]]; then
            as_root rm -f "$ucm_target"
            echo "Reverted $ucm_target."
          fi
        else
          printf 'Install Patch 05a J714 HPAI 3-ch mic UCM2 profile live and verify? [y/N]: '
          local i_ucm=""
          read -r i_ucm || true
          if [[ ${i_ucm,,} == y || ${i_ucm,,} == yes ]]; then
            as_root bash -euo pipefail -c '
              dst=$1
              install -d -m 0755 "$(dirname "$dst")"
              cat > "$dst" <<'\''UCM'\''
Syntax 7

# The J714 (MacBook Pro 14" M5 Pro/Max) three-microphone array on the T6050 AOP.
# Its driver (t8152-aop-audio) has no "Internal Mic Jack" lid control.
SectionUseCase."HiFi" {
	Comment "Default"
	File "/conf.d/aop_audio/3chan/HiFi.conf"
}
UCM
              echo "Installed: $dst"
              echo "=== Verification: alsaucm -c hw:AppleJ714HPAI ==="
              alsaucm -c hw:AppleJ714HPAI list _verbs
              alsaucm -c hw:AppleJ714HPAI set _verb HiFi list _devices
            ' _ "$ucm_target" || true
            if [[ -n $owner ]]; then
              local uid
              uid=$(id -u "$owner" 2>/dev/null || true)
              if [[ -n $uid && -d /run/user/$uid ]]; then
                echo "Restarting user PipeWire / WirePlumber to pick up new UCM2 profile..."
                as_root runuser -u "$owner" -- env XDG_RUNTIME_DIR="/run/user/$uid" \
                  systemctl --user restart pipewire pipewire-pulse wireplumber 2>/dev/null || true
              fi
            fi
          fi
        fi
        pause_prompt
        ;;
      4)
        echo "=== Touch ID / SEP Status ==="
        ls -la /dev/sep* 2>&1 || true
        if [[ -z $owner ]]; then
          echo "Could not determine non-root owner account; run 'fprintd-enroll' as your user."
        elif command -v fprintd-enroll >/dev/null 2>&1; then
          fprintd-list "$owner" 2>&1 || true
          printf '\nEnroll a Touch ID finger for %s now? [y/N]: ' "$owner"
          local e_ans=""
          read -r e_ans || true
          if [[ ${e_ans,,} == y || ${e_ans,,} == yes ]]; then
            as_root runuser -u "$owner" -- fprintd-enroll || true
            fprintd-list "$owner" 2>&1 || true
          fi
        else
          echo "fprintd-enroll not installed."
        fi
        pause_prompt
        ;;
      5)
        local ovr="/etc/NetworkManager/conf.d/99-wifi-backend-override.conf"
        echo "=== Effective NetworkManager Wi-Fi Backend ==="
        NetworkManager --print-config 2>/dev/null | grep -E '^\[device|wifi\.backend' || echo "(NetworkManager not installed)"
        echo ""
        if [[ -f $ovr ]]; then
          echo "Override currently active ($ovr): forcing wpa_supplicant."
          printf 'Remove override (return to omarchy-mac iwd default) and restart NetworkManager? [y/N]: '
          local t_ans=""
          read -r t_ans || true
          if [[ ${t_ans,,} == y || ${t_ans,,} == yes ]]; then
            as_root rm -f "$ovr"
            as_root systemctl restart NetworkManager || true
            echo "Removed override and restarted NetworkManager."
          fi
        else
          echo "No override active (using distro/omarchy-mac default)."
          printf 'Create fallback override forcing wpa_supplicant and restart NetworkManager? [y/N]: '
          local t_ans=""
          read -r t_ans || true
          if [[ ${t_ans,,} == y || ${t_ans,,} == yes ]]; then
            as_root bash -euo pipefail -c '
              install -d -m 0755 /etc/NetworkManager/conf.d
              printf "[device]\nwifi.backend=wpa_supplicant\n" > "$1"
              systemctl restart NetworkManager
            ' _ "$ovr" || true
            echo "Switched NetworkManager wifi.backend to wpa_supplicant."
          fi
        fi
        pause_prompt
        ;;
      6)
        echo "=== aurora-diag ==="
        if command -v aurora-diag >/dev/null 2>&1; then
          as_root aurora-diag 2>&1 || true
        else
          echo "(aurora-diag not installed yet — installed during Step 2)"
        fi
        echo ""
        echo "=== journalctl -b -p err (last 40 lines) ==="
        as_root journalctl -b -p err --no-pager 2>&1 | tail -n 40 || true
        pause_prompt
        ;;
      7)
        echo "=== macOS ._ AppleDouble files on /boot/efi ==="
        local ad_cnt=0
        ad_cnt=$(as_root find /boot/efi -name '._*' 2>/dev/null | tee /dev/stderr | wc -l | tr -d ' ')
        if (( ad_cnt > 0 )); then
          printf '\nRemove these %d harmless macOS ._* metadata files from /boot/efi? [y/N]: ' "$ad_cnt"
          local c_ans=""
          read -r c_ans || true
          if [[ ${c_ans,,} == y || ${c_ans,,} == yes ]]; then
            as_root find /boot/efi -name '._*' -delete
            sync
            echo "Cleaned $ad_cnt AppleDouble files from /boot/efi."
          fi
        else
          echo "(none found)"
        fi
        pause_prompt
        ;;
      8)
        if [[ ! -e /var/lib/omarchy/limine.enabled ]]; then
          echo "Limine UKI takeover is not active yet (/var/lib/omarchy/limine.enabled missing)."
        else
          as_root bash -c '
            systemctl reset-failed snapper-cleanup.service 2>/dev/null || true
            systemctl enable --now limine-snapper-sync.service
            systemctl status limine-snapper-sync.service --no-pager
          ' || true
        fi
        pause_prompt
        ;;
      0|q|"")
        break
        ;;
    esac
  done
}

# ---------------------------------------------------------------------------
# Interactive Menu TUI
# ---------------------------------------------------------------------------
step_marker() {
  local is_done=$1 step_num=$2 next_step=$3
  if [[ $is_done -eq 1 ]]; then
    printf '%s[x]%s' "$C_GREEN" "$C_RESET"
  elif [[ $step_num -eq $next_step ]]; then
    printf '%s[>]%s' "$C_BOLD$C_YELLOW" "$C_RESET"
  else
    printf '[ ]'
  fi
}

run_menu() {
  detect_hardware
  while true; do
    clear 2>/dev/null || true

    local cpus cpu_disp net_sum net_disp stage receipts brg_free
    cpus=$(get_online_cpus)
    if [[ $cpus =~ ^[0-9]+$ && $EXPECTED_CPUS -gt 0 && $cpus -lt $EXPECTED_CPUS ]]; then
      cpu_disp="${C_RED}${cpus}/${EXPECTED_CPUS} (CTXR WARN #539)${C_RESET}"
    elif [[ $EXPECTED_CPUS -gt 0 ]]; then
      cpu_disp="${C_GREEN}${cpus}/${EXPECTED_CPUS} OK${C_RESET}"
    else
      cpu_disp="${cpus}"
    fi

    net_sum=$(get_net_summary)
    if [[ $net_sum == ONLINE* ]]; then
      net_disp="${C_GREEN}${net_sum}${C_RESET}"
    else
      net_disp="${C_YELLOW}${net_sum} (press W for Wi-Fi)${C_RESET}"
    fi

    stage=$(get_os_stage)
    receipts=$(count_receipts)
    brg_free=$(df -h "$BRIDGE_DIR" 2>/dev/null | awk 'NR==2{print $4" free"}')

    # Auto-detect progress across reboots
    local d1=0 d2=0 d3=0 d4=0 d5=0 d6=0 d7=0 next=0
    [[ -f $RECEIPT_DIR/01-alarm-baseline.md ]] && d1=1
    if [[ -d /usr/share/omarchy || -f $RECEIPT_DIR/02-omarchy-layering.md ]]; then d2=1; fi
    if [[ -e /var/lib/omarchy/limine.enabled || -f $RECEIPT_DIR/03-limine-takeover.md ]]; then d3=1; fi
    [[ -f $RECEIPT_DIR/04a-audio-baseline.md ]] && d4=1
    [[ -f $RECEIPT_DIR/04b-mic-3ch.md ]] && d5=1
    [[ -f $RECEIPT_DIR/05-boot-and-peripherals.md ]] && d6=1
    [[ -f $RECEIPT_DIR/04c-aid40-post-ladder.md ]] && d7=1

    if [[ $d1 -eq 0 ]]; then next=1
    elif [[ $d2 -eq 0 ]]; then next=2
    elif [[ $d3 -eq 0 ]]; then next=3
    elif [[ $d4 -eq 0 ]]; then next=4
    elif [[ $d5 -eq 0 ]]; then next=5
    elif [[ $d6 -eq 0 ]]; then next=6
    fi

    printf '%s======================================================================%s\n' "$C_BLUE" "$C_RESET"
    printf ' %sOmarchy / Apple Silicon Bring-Up & Hardware Verification Menu%s\n' "$C_BOLD" "$C_RESET"
    printf '%s======================================================================%s\n' "$C_BLUE" "$C_RESET"
    local hw_label="$DT_MODEL ($PROFILE_MATCHED)"
    if [[ -n $BOARD_NAME ]]; then
      hw_label="$BOARD_NAME${BOARD_MODEL_ID:+ [$BOARD_MODEL_ID]} ($PROFILE_MATCHED)"
    fi
    printf ' Hardware : %s\n' "$hw_label"
    printf ' Kernel   : %s  |  CPUs: %s\n' "$(uname -r)" "$cpu_disp"
    printf ' OS Stage : %s\n' "$stage"
    printf ' Network  : %s\n' "$net_disp"
    printf ' Bridge   : %s (%s, %s receipt(s))\n' "$BRIDGE_DIR" "${brg_free:-?}" "$receipts"
    if [[ $(id -u) -ne 0 ]]; then
      printf ' %sNotice   : Running as non-root (actions will elevate via sudo)%s\n' "$C_YELLOW" "$C_RESET"
    fi
    printf '%s----------------------------------------------------------------------%s\n' "$C_BLUE" "$C_RESET"

    printf ' %sBring-Up Steps%s  ([x]=done  [>]=recommended next)\n' "$C_BOLD" "$C_RESET"
    printf '  1) %s Step 1: Collect Bare-Metal Aurora ALARM Baseline\n' "$(step_marker "$d1" 1 "$next")"
    printf '  2) %s Step 2: Layer Signed Omarchy 4.6 Safely (requires Wi-Fi -> reboot)\n' "$(step_marker "$d2" 2 "$next")"
    printf '  3) %s Step 3: Safe Limine UKI Takeover (protocol: efi -> bless & reboot)\n' "$(step_marker "$d3" 3 "$next")"
    printf '  4) %s Step 4a: Audio / UCM2 / Speaker Safety Baseline\n' "$(step_marker "$d4" 4 "$next")"
    printf '  5) %s Step 4b: 3-Ch Mic Capture & Analyzer (10s quiet + 20s speech)\n' "$(step_marker "$d5" 5 "$next")"
    printf '  6) %s Step 5: Initramfs, Touch ID, GPU & Peripherals Verification\n' "$(step_marker "$d6" 6 "$next")"
    printf '  7) %s Step 4c: Post-AID40 Speaker Ladder Amp-Fault Check (optional)\n' "$(step_marker "$d7" 7 "$next")"

    printf '\n %sDiagnostics, Wi-Fi & Maintenance%s\n' "$C_BOLD" "$C_RESET"
    printf '  T) Live 1-Screen Hardware Health Triage (PASS/WARN/FAIL -> 00-live-triage.md)\n'
    printf '  W) Wi-Fi Status & Guided Connect (nmtui / nmcli / iwctl)\n'
    printf '  M) Maintenance, Post-Boot Fixes & Hardware Extras (UCM2 / Touch ID / fstab / Wi-Fi)\n'
    printf '  B) Run aurora-bless (pick default boot OS)\n'
    printf '  C) Verify SHA-256 Checksums of Bridge Files\n'
    printf '  V) View Saved Receipts & Command Logs\n'
    printf '  S) %sSOS Emergency Diagnostic Bundle%s (-> inbox-mac/99-sos-diag.md)\n' "$C_RED" "$C_RESET"
    printf '  R) Reboot Linux now\n'
    printf '  P) %sFinish, Sync, Unmount Bridge & Return to macOS%s\n' "$C_GREEN" "$C_RESET"
    printf '  Q) Quit menu to shell\n'
    printf '%s======================================================================%s\n' "$C_BLUE" "$C_RESET"

    local choice=""
    printf 'Select an option: '
    read -r choice || break
    printf '\n'

    case "${choice,,}" in
      1)
        run_logged baseline as_root env BRIDGE_DIR="$BRIDGE_DIR" bash "$BRIDGE_DIR/scripts/01-collect-alarm-baseline.sh" || true
        pause_prompt
        ;;
      2)
        if [[ $(get_net_summary) != ONLINE* ]]; then
          printf '%sYou are currently OFFLINE — Step 2 requires internet access.%s\n' "$C_YELLOW" "$C_RESET"
          printf 'Open [W] Guided Wi-Fi Setup now? [Y/n]: '
          local w_ans=""
          read -r w_ans || true
          if [[ ${w_ans,,} != n && ${w_ans,,} != no ]]; then
            run_wifi_interactive
          fi
        fi
        if [[ $(get_net_summary) == ONLINE* ]]; then
          local owner_for_layer
          owner_for_layer=$(detect_owner_user || true)
          run_logged layer as_root env BRIDGE_DIR="$BRIDGE_DIR" ${owner_for_layer:+OWNER_USER="$owner_for_layer"} \
            bash "$BRIDGE_DIR/scripts/02-layer-omarchy-live.sh" || true
          printf '\n%sNext:%s Press [R] to reboot into Omarchy once layering succeeds.\n' "$C_CYAN" "$C_RESET"
        else
          printf '%sStill offline — skipping Step 2 until Wi-Fi is connected.%s\n' "$C_YELLOW" "$C_RESET"
        fi
        pause_prompt
        ;;
      3)
        if [[ ! -x /usr/lib/omarchy-aurora/boot ]]; then
          printf '%sCannot run Step 3 yet: /usr/lib/omarchy-aurora/boot is not installed.%s\n' "$C_YELLOW" "$C_RESET"
          printf 'Complete Step [2] (Layer Omarchy) with Wi-Fi connected and reboot first.\n'
        else
          local esp_avail_mb=0
          esp_avail_mb=$(df -Pm /boot/efi 2>/dev/null | awk 'NR==2{print $4+0}')
          if (( esp_avail_mb < 80 )); then
            printf '%sWarning: /boot/efi has only %d MB free (UKI needs ~65 MB).%s\n' "$C_YELLOW" "$esp_avail_mb" "$C_RESET"
          fi
          run_logged limine as_root env BRIDGE_DIR="$BRIDGE_DIR" bash "$BRIDGE_DIR/scripts/03-limine-takeover-safe.sh" || true
          printf '\n%sNext:%s Optionally press [B] for aurora-bless, then [R] to reboot into Limine UKI.\n' "$C_CYAN" "$C_RESET"
        fi
        pause_prompt
        ;;
      4)
        run_logged audio as_root env BRIDGE_DIR="$BRIDGE_DIR" OUT_FILE="$RECEIPT_DIR/04a-audio-baseline.md" \
          bash "$BRIDGE_DIR/scripts/04-verify-audio-and-mic.sh" || true
        pause_prompt
        ;;
      5)
        run_logged mic as_root bash "$BRIDGE_DIR/run.sh" mic || true
        pause_prompt
        ;;
      6)
        run_logged peripherals as_root env BRIDGE_DIR="$BRIDGE_DIR" bash "$BRIDGE_DIR/scripts/05-verify-boot-and-peripherals.sh" || true
        pause_prompt
        ;;
      7)
        run_logged audio-post as_root env BRIDGE_DIR="$BRIDGE_DIR" OUT_FILE="$RECEIPT_DIR/04c-aid40-post-ladder.md" \
          bash "$BRIDGE_DIR/scripts/04-verify-audio-and-mic.sh" || true
        pause_prompt
        ;;
      t)
        run_logged triage as_root bash "$BRIDGE_DIR/run.sh" triage || true
        pause_prompt
        ;;
      w)
        run_wifi_interactive
        ;;
      m)
        run_maintenance_menu
        ;;
      b)
        if command -v aurora-bless >/dev/null 2>&1; then
          as_root aurora-bless || true
        else
          echo "aurora-bless not found on PATH."
        fi
        pause_prompt
        ;;
      c)
        (cd "$BRIDGE_DIR" && sha256sum -c SHA256SUMS.txt) || true
        pause_prompt
        ;;
      v)
        view_receipts_and_logs
        ;;
      s)
        run_logged sos as_root bash "$BRIDGE_DIR/run.sh" sos || true
        pause_prompt
        ;;
      r)
        local r_ans=""
        printf 'Sync bridge and reboot Linux now? [y/N]: '
        read -r r_ans || true
        if [[ ${r_ans,,} == y || ${r_ans,,} == yes ]]; then
          sync
          as_root systemctl reboot
        fi
        ;;
      p)
        as_root bash "$BRIDGE_DIR/run.sh" done-interactive
        ;;
      q)
        echo "Exiting to shell. Run 'sudo $0' anytime to reopen the menu."
        break
        ;;
      "")
        ;;
      *)
        printf '%sUnknown option: %s%s\n' "$C_RED" "$choice" "$C_RESET"
        sleep 1
        ;;
    esac
  done
}

# ---------------------------------------------------------------------------
# Entrypoint dispatch
# ---------------------------------------------------------------------------
if [[ $# -eq 0 ]]; then
  if [[ -t 0 && -t 1 ]]; then
    CMD="menu"
  else
    CMD="help"
  fi
else
  CMD=$1
  shift || true
fi

case "$CMD" in
  menu)
    run_menu
    ;;
  help|-h|--help)
    usage
    ;;
  verify)
    (cd "$BRIDGE_DIR" && sha256sum -c SHA256SUMS.txt)
    ;;
  triage)
    run_triage
    ;;
  wifi)
    if [[ -t 0 && -t 1 && ${1:-} != --status ]]; then
      run_wifi_interactive
    else
      run_wifi_status
    fi
    ;;
  baseline)
    require_root
    exec env BRIDGE_DIR="$BRIDGE_DIR" bash "$BRIDGE_DIR/scripts/01-collect-alarm-baseline.sh" "$@"
    ;;
  layer)
    require_root
    exec env BRIDGE_DIR="$BRIDGE_DIR" bash "$BRIDGE_DIR/scripts/02-layer-omarchy-live.sh" "$@"
    ;;
  limine)
    require_root
    exec env BRIDGE_DIR="$BRIDGE_DIR" bash "$BRIDGE_DIR/scripts/03-limine-takeover-safe.sh" "$@"
    ;;
  bless)
    require_root
    exec aurora-bless "$@"
    ;;
  audio)
    require_root
    exec env BRIDGE_DIR="$BRIDGE_DIR" OUT_FILE="$RECEIPT_DIR/04a-audio-baseline.md" \
      bash "$BRIDGE_DIR/scripts/04-verify-audio-and-mic.sh" "$@"
    ;;
  mic)
    do_mic_capture "$@"
    ;;
  audio-post)
    require_root
    exec env BRIDGE_DIR="$BRIDGE_DIR" OUT_FILE="$RECEIPT_DIR/04c-aid40-post-ladder.md" \
      bash "$BRIDGE_DIR/scripts/04-verify-audio-and-mic.sh" "$@"
    ;;
  peripherals)
    require_root
    exec env BRIDGE_DIR="$BRIDGE_DIR" bash "$BRIDGE_DIR/scripts/05-verify-boot-and-peripherals.sh" "$@"
    ;;
  sos)
    run_sos
    ;;
  status)
    printf 'Receipts in %s:\n' "$RECEIPT_DIR"
    ls -lh "$RECEIPT_DIR" 2>/dev/null || echo "(empty)"
    if [[ -d $LOG_DIR ]]; then
      printf '\nLogs in %s:\n' "$LOG_DIR"
      ls -lh "$LOG_DIR" 2>/dev/null || true
    fi
    ;;
  done)
    do_finish_and_unmount no
    ;;
  done-interactive)
    do_finish_and_unmount ask
    ;;
  *)
    echo "Unknown command: $CMD" >&2
    usage >&2
    exit 2
    ;;
esac
