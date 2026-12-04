#!/usr/bin/env bash
# Audit-hardened audio, UCM2, raw 3-ch mic, and AID40 speaker pre-flight / fault checker.
# Captures structured telemetry to /mnt/bridge/inbox-mac/04-audio-mic-receipt.md.
set -euo pipefail

BRIDGE_DIR=${BRIDGE_DIR:-/mnt/bridge}
OUT_FILE=${OUT_FILE:-"$BRIDGE_DIR/inbox-mac/04-audio-mic-receipt.md"}
SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
ANALYZER="$SCRIPT_DIR/04-analyze-3ch-mic.py"
RECORD_MIC=${RECORD_MIC:-0}

WORK_DIR=${WORK_DIR:-}
mkdir -p "$(dirname "$OUT_FILE")"
if (( RECORD_MIC )); then
  WORK_DIR=${WORK_DIR:-$(mktemp -d /tmp/j714s-audio-qa.XXXXXX)}
  mkdir -p "$WORK_DIR"
fi

section() {
  printf '\n## %s\n\n```text\n' "$1"
}

end_section() {
  printf '```\n'
}

run_cap() {
  "$@" 2>&1 || printf '(exited %d)\n' "$?"
}

check_amp_faults() {
  if ! command -v amixer >/dev/null 2>&1; then
    printf 'amixer not found\n'
    return 0
  fi
  local ctrl val vals count=0 nonzero=0
  while IFS= read -r ctrl; do
    [[ -n $ctrl ]] || continue
    ((count += 1))
    val=$(amixer -c AppleJ714 cget "$ctrl" 2>&1 | grep ': values=' || true)
    vals=${val#*: values=}
    printf '%s -> %s\n' "$ctrl" "${val:-(unreadable)}"
    if [[ -z $vals || ! $vals =~ ^0(,0)*$ ]]; then
      nonzero=1
    fi
  done < <(amixer -c AppleJ714 controls 2>/dev/null | grep -i 'Amp Fault Status' || true)
  if (( count == 0 )); then
    printf 'ALERT: No Amp Fault Status controls found on card AppleJ714!\n'
  elif (( nonzero )); then
    printf 'ALERT: Non-zero or unreadable Amp Fault Status detected (check bit 2 TDM_CLOCK)!\n'
  else
    printf 'OK: All %d sn012776 Amp Fault Status controls report 0\n' "$count"
  fi
}

{
  printf '# J714s Audio, UCM2, 3-Ch Mic & AID40 Safety Receipt\n\n'
  printf -- '- Generated UTC: `%s`\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"

  section "ALSA Cards & PCM Devices"
  run_cap cat /proc/asound/cards
  run_cap aplay -l
  run_cap arecord -l
  end_section

  section "UCM2 Inspection (AppleJ714 & AppleJ714HPAI)"
  if command -v alsaucm >/dev/null 2>&1; then
    printf -- '--- hw:AppleJ714 ---\n'
    run_cap alsaucm -c hw:AppleJ714 list _verbs
    run_cap alsaucm -c hw:AppleJ714 set _verb HiFi list _devices
    printf -- '--- hw:AppleJ714HPAI ---\n'
    run_cap alsaucm -c hw:AppleJ714HPAI list _verbs
    run_cap alsaucm -c hw:AppleJ714HPAI set _verb HiFi list _devices
  else
    printf 'alsaucm not installed\n'
  fi
  end_section

  section "speakerguardd v2 Provisioning, Gate, Selfcheck, Mic Graph & Clock Settle"
  for f in /var/lib/speakerguardd/provision.json /var/lib/speakerguardd/selfcheck.bind /var/lib/speakerguardd/selfcheck.json /var/lib/speakerguardd/mic.json /run/speakerguardd-graph/speakerguardd-owns-speakers; do
    if [[ -r $f ]]; then
      printf -- '--- %s ---\n' "$f"
      cat "$f"
      printf '\n'
    else
      printf 'absent: %s\n' "$f"
    fi
  done
  if [[ -x /usr/lib/speakerguardd-v2/speakerguardd-gate ]]; then
    printf -- '--- speakerguardd-gate explain ---\n'
    run_cap /usr/lib/speakerguardd-v2/speakerguardd-gate explain
  fi
  if command -v chronyc >/dev/null 2>&1; then
    printf -- '--- chronyc tracking (t6050-aop-audio uses timer scheduling speaker_irq=False) ---\n'
    run_cap chronyc tracking
  fi
  if [[ -x /usr/lib/speakerguardd-v2/speakerguardd-selfcheck ]]; then
    if [[ -r /var/lib/speakerguardd/params.bin ]]; then
      printf -- '--- speakerguardd-selfcheck verify ---\n'
      run_cap /usr/lib/speakerguardd-v2/speakerguardd-selfcheck verify --params /var/lib/speakerguardd/params.bin
    else
      printf 'absent: /var/lib/speakerguardd/params.bin (selfcheck verify skipped)\n'
    fi
    printf -- '--- speakerguardd-selfcheck mic ---\n'
    run_cap /usr/lib/speakerguardd-v2/speakerguardd-selfcheck mic
  fi
  end_section

  section "sn012776 Amp Fault Status & Speaker Protection State"
  check_amp_faults
  if command -v amixer >/dev/null 2>&1; then
    run_cap amixer -c AppleJ714 cget "name='Speaker Playback Mux'"
    run_cap amixer -c AppleJ714 cget "name='Speaker Protection'"
  fi
  end_section

  if (( RECORD_MIC )); then
    # AppleJ714HPAI hardware PCM natively exposes FLOAT_LE (verified on J714s); fall back to S32_LE if needed.
    record_hpai_wav() {
      local out_wav=$1 dur=$2
      if arecord -D hw:AppleJ714HPAI,0 -c 3 -r 48000 -f FLOAT_LE -d "$dur" "$out_wav" 2>&1; then
        return 0
      fi
      printf 'FLOAT_LE failed, retrying with S32_LE...\n'
      arecord -D hw:AppleJ714HPAI,0 -c 3 -r 48000 -f S32_LE -d "$dur" "$out_wav" 2>&1
    }

    section "Raw 3-Channel Mic Measurement (hw:AppleJ714HPAI,0 @ 48kHz FLOAT_LE/S32_LE)"
    rm -f "$WORK_DIR/quiet.wav" "$WORK_DIR/speech.wav"
    printf '[MIC QA] Recording 10s quiet room baseline...\n'
    printf '[MIC QA] Recording 10s quiet room baseline...\n' >&2
    if record_hpai_wav "$WORK_DIR/quiet.wav" 10; then
      run_cap python3 "$ANALYZER" "$WORK_DIR/quiet.wav"
    else
      printf 'ERROR: arecord failed for quiet.wav\n'
    fi
    printf '\n[MIC QA] Speak normally at arm length for 20s (starting now)...\n'
    printf '\n[MIC QA] Speak normally at arm length for 20s (starting now)...\n' >&2
    if record_hpai_wav "$WORK_DIR/speech.wav" 20; then
      run_cap python3 "$ANALYZER" "$WORK_DIR/speech.wav"
    else
      printf 'ERROR: arecord failed for speech.wav\n'
    fi
    end_section
  else
    section "Raw 3-Channel Mic Measurement"
    printf 'Skipped (re-run with sudo RECORD_MIC=1 %s to capture 10s quiet + 20s speech WAVs and run 04-analyze-3ch-mic.py)\n' "$0"
    end_section
  fi
} > "$OUT_FILE"

if (( RECORD_MIC )); then
  printf 'Audio & mic receipt written to %s (WAVs in %s)\n' "$OUT_FILE" "$WORK_DIR"
else
  printf 'Audio receipt written to %s\n' "$OUT_FILE"
fi
