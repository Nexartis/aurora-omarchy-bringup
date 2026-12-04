#!/usr/bin/env bash
# Safe 420-second protected playback ladder for speakerguardd v2 qualification.
# NEVER bypasses speaker protection; aborts immediately if speakerguardd-v2 is not
# active, does not own speakers, or any amp fault control is non-zero.
set -euo pipefail

if [[ $(id -u) != 0 ]]; then
  echo "Run as root (sudo) so SIGKILL supervisor failover runs without prompting mid-ladder." >&2
  exit 1
fi

USER_NAME=${TARGET_USER:-${SUDO_USER:?Set TARGET_USER or run via sudo}}
USER_UID=$(id -u "$USER_NAME")
USER_RT="/run/user/${USER_UID}"
CARD=${ALSA_CARD:-$(aplay -l 2>/dev/null | sed -nE 's/^card [0-9]+: (AppleJ[0-9]+[A-Za-z0-9]*) \[.*/\1/p' | head -n 1)}
BOARD_SHORT=${BOARD_SHORT:-$(printf '%s' "$CARD" | tr '[:upper:]' '[:lower:]' | sed 's/^apple//')}
SINK_NAME=${SGV2_SINK:-"sgv2.voicing.${BOARD_SHORT}"}
MIC_NAME=${SGV2_MIC:-"sgv2.mic.${BOARD_SHORT}"}
ENGINE_WATCH=${ENGINE_WATCH:-$(command -v engine-watch || echo "/home/${USER_NAME}/Projects/speakerguardd/target/release/examples/engine-watch")}
OUT_DIR=${OUT_DIR:-/tmp/sgv2-ladder}
RESTORE_VOL=${RESTORE_VOL:-0.40}

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
mkdir -p "$OUT_DIR"

as_user() {
  runuser -u "$USER_NAME" -- env XDG_RUNTIME_DIR="$USER_RT" DBUS_SESSION_BUS_ADDRESS="unix:path=${USER_RT}/bus" "$@"
}

check_amp_faults() {
  local ctrl val vals nonzero=0 count=0
  while IFS= read -r ctrl; do
    [[ -n $ctrl ]] || continue
    ((count += 1))
    val=$(amixer -c "$CARD" cget "$ctrl" 2>&1 | grep ': values=' || true)
    vals=${val#*: values=}
    printf '%s -> %s\n' "$ctrl" "${val:-(unreadable)}"
    if [[ -z $vals || ! $vals =~ ^0(,0)*$ ]]; then
      nonzero=1
    fi
  done < <(amixer -c "$CARD" controls 2>/dev/null | grep -i 'Amp Fault Status' || true)
  if (( count == 0 || nonzero != 0 )); then
    echo "ABORT: Amp fault check failed on card=$CARD (count=$count nonzero=$nonzero)" >&2
    return 1
  fi
  echo "OK: All $count Amp Fault Status controls on $CARD report 0"
}

PLAY_PID=""
MIC_PID=""
WATCH_PID=""
SINK_ID=""

stop_user_proc() {
  local wrapper_pid=$1
  [[ -n $wrapper_pid ]] || return 0
  # Terminate child processes (e.g., pw-record under runuser) cleanly before waiting.
  pkill -INT -P "$wrapper_pid" 2>/dev/null || true
  kill -INT "$wrapper_pid" 2>/dev/null || true
}

cleanup() {
  stop_user_proc "$PLAY_PID"
  stop_user_proc "$MIC_PID"
  stop_user_proc "$WATCH_PID"
  if [[ -n $SINK_ID ]]; then
    as_user wpctl set-volume "$SINK_ID" "$RESTORE_VOL" 2>/dev/null || true
  fi
}
trap cleanup EXIT

echo "=== 1. PRE-LADDER SAFETY GATE (card=$CARD sink=$SINK_NAME mic=$MIC_NAME) ==="
systemctl is-active --quiet speakerguardd-v2.service || { echo "ABORT: speakerguardd-v2.service not active"; exit 1; }
test -f /run/speakerguardd-graph/speakerguardd-owns-speakers || { echo "ABORT: speakerguardd-owns-speakers missing"; exit 1; }
test -r "/run/speakerguardd/${USER_UID}/engine" || { echo "ABORT: /run/speakerguardd/${USER_UID}/engine missing"; exit 1; }
test -x "$ENGINE_WATCH" || { echo "ABORT: engine-watch not found at $ENGINE_WATCH"; exit 1; }
check_amp_faults

SINK_ID=$(as_user pw-dump | python3 -c "
import sys, json
for o in json.load(sys.stdin):
    if o.get('info', {}).get('props', {}).get('node.name') == '$SINK_NAME':
        print(o['id']); break
")
[[ -n $SINK_ID ]] || { echo "ABORT: PipeWire sink $SINK_NAME not found"; exit 1; }

WAV="$OUT_DIR/pink-420s-rms8.wav"
if [[ ! -s $WAV ]]; then
  echo "Synthesizing 420s zero-clip -8.8 dBFS RMS stereo pink noise -> $WAV"
  ffmpeg -y \
    -f lavfi -i "anoisesrc=d=420:c=pink:r=48000:a=0.5:seed=101" \
    -f lavfi -i "anoisesrc=d=420:c=pink:r=48000:a=0.5:seed=202" \
    -filter_complex "[0:a][1:a]amerge=inputs=2,alimiter=level_in=5.3:limit=0.94:attack=0.5:release=15:level=disabled" \
    -c:a pcm_s32le "$WAV" 2>/dev/null
fi

CSV="$OUT_DIR/ladder.csv"
LOG="$OUT_DIR/ladder.log"
MIC_WAV="$OUT_DIR/ladder-mic.wav"
rm -f "$CSV" "$LOG" "$MIC_WAV"
START_UTC=$(date -u +"%Y-%m-%d %H:%M:%S")

echo "=== 2. STARTING ENGINE-WATCH (450s) & MIC CAPTURE ==="
as_user "$ENGINE_WATCH" "/run/speakerguardd/${USER_UID}/engine" "$CSV" 450 >"$LOG" 2>&1 &
WATCH_PID=$!
as_user pw-record --target "$MIC_NAME" --rate 48000 --channels 1 --format s32 "$MIC_WAV" >/dev/null 2>&1 &
MIC_PID=$!
sleep 2

echo "=== 3. RUNNING 0.30 / 0.60 / 1.00 LADDER (60 / 60 / 300s) + SIGKILL AT t=270s ==="
as_user wpctl set-mute "$SINK_ID" 0
as_user wpctl set-volume "$SINK_ID" 0.30
as_user pw-play --target "$SINK_NAME" "$WAV" &
PLAY_PID=$!

sleep 60; as_user wpctl set-volume "$SINK_ID" 0.60
sleep 60; as_user wpctl set-volume "$SINK_ID" 1.00
sleep 150; systemctl kill -s KILL speakerguardd-v2.service || true

wait "$PLAY_PID" || true
PLAY_PID=""

stop_user_proc "$MIC_PID"
wait "$MIC_PID" 2>/dev/null || true
MIC_PID=""

as_user wpctl set-volume "$SINK_ID" "$RESTORE_VOL"
wait "$WATCH_PID" || true
WATCH_PID=""

echo "=== 4. POST-LADDER SAFETY & METRICS ==="
check_amp_faults
amixer -c "$CARD" cget "name='Speaker Protection'" || true
python3 "$SCRIPT_DIR/07-analyze-ladder-csv.py" "$CSV" --mic "$MIC_WAV"
journalctl --no-hostname --since "$START_UTC" -o short-precise --no-pager \
  | grep -E 'SIGKILL|Speaker protection|thermal:|protection granted|protection released' | tail -n 30 || true
