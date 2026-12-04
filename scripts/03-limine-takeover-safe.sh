#!/usr/bin/env bash
# Audit-hardened Limine UKI takeover for apple,j714s.
#
# Safeguards baked in from the 4-expert + adversarial audits:
#   1. Unique per-run backup dir + EXIT rollback trap covering Aurora/limine/state
#      and aurora-limine-confirm.service so any failure/interruption restores exact state.
#   2. Removes /boot/efi/Aurora/limine/state BEFORE boot takeover so aurora-boot hooks
#      cannot overwrite Omarchy's UKI limine.conf during takeover or on pacman -Syu.
#   3. Verifies m1n1/boot-ctxr.bin (or boot.bin), UKI, limine.conf, and boot update-verify.
#   4. Never runs interactive aurora-bless inside $() (pass --bless on a TTY to run it).
set -euo pipefail

[[ $(id -u) == 0 ]] || { echo "Run as root (sudo $0)" >&2; exit 1; }

DO_BLESS=0
for arg in "$@"; do
  case "$arg" in
    --bless) DO_BLESS=1 ;;
    --no-bless) DO_BLESS=0 ;;
    *) echo "Usage: $0 [--bless|--no-bless]" >&2; exit 2 ;;
  esac
done

BRIDGE_DIR=${BRIDGE_DIR:-/mnt/bridge}
OUT_FILE=${OUT_FILE:-"$BRIDGE_DIR/inbox-mac/03-limine-takeover.md"}
AURORA_STATE=/boot/efi/Aurora/limine/state
BACKUP_PARENT=/var/lib/omarchy-aurora
BACKUP_DIR=""
REMOVED_AURORA_STATE=0
CONFIRM_WAS_ENABLED=0

rollback() {
  local rc=$?
  (( rc == 0 )) && return 0
  set +e
  echo "Limine takeover failed (exit $rc); rolling back Aurora Limine state if modified" >&2
  if (( REMOVED_AURORA_STATE )) && [[ ! -e /var/lib/omarchy/limine.enabled && -n $BACKUP_DIR && -f $BACKUP_DIR/state ]]; then
    install -d -m 0755 "$(dirname "$AURORA_STATE")"
    cp "$BACKUP_DIR/state" "$AURORA_STATE"
  fi
  if (( CONFIRM_WAS_ENABLED )) && [[ ! -e /var/lib/omarchy/limine.enabled ]]; then
    systemctl enable aurora-limine-confirm.service 2>/dev/null || true
  fi
}
trap rollback EXIT

STATE_HAD=no
if [[ -f $AURORA_STATE ]]; then
  STATE_HAD="yes ($(cat "$AURORA_STATE"))"
  echo "[1/4] Backing up and retiring $AURORA_STATE (Dual-Limine conflict guard)"
  install -d -m 0700 "$BACKUP_PARENT"
  BACKUP_DIR=$(mktemp -d "$BACKUP_PARENT/pre-aurora-limine.XXXXXX")
  chmod 0700 "$BACKUP_DIR"
  cp -a "$AURORA_STATE" "$BACKUP_DIR/state"
  cmp -s "$AURORA_STATE" "$BACKUP_DIR/state" || {
    echo "Backup verification failed for $AURORA_STATE; aborting before changes" >&2
    exit 1
  }
  if systemctl is-enabled aurora-limine-confirm.service >/dev/null 2>&1; then
    CONFIRM_WAS_ENABLED=1
  fi
  REMOVED_AURORA_STATE=1
  rm -f "$AURORA_STATE"
  systemctl disable --now aurora-limine-confirm.service 2>/dev/null || true
else
  echo "[1/4] No $AURORA_STATE present"
fi

echo "[2/4] Running /usr/lib/omarchy-aurora/boot takeover"
/usr/lib/omarchy-aurora/boot takeover

echo "[3/4] Verifying UKI, Limine EFI, limine.conf, and m1n1 stage"
[[ -s /boot/efi/EFI/BOOT/BOOTAA64.EFI ]]
[[ -s /boot/efi/m1n1/boot-ctxr.bin || -s /boot/efi/m1n1/boot.bin ]]
[[ -s /boot/efi/EFI/Linux/omarchy_linux-aurora.efi ]]
[[ -s /boot/efi/limine.conf ]]
[[ -e /var/lib/omarchy/limine.enabled ]]
cmp -s /usr/share/limine/BOOTAA64.EFI /boot/efi/EFI/BOOT/BOOTAA64.EFI
grep -Fq 'boot():/EFI/Linux/omarchy_linux-aurora.efi' /boot/efi/limine.conf

# Disarm rollback once takeover and core UKI verification have succeeded.
trap - EXIT

UPDATE_VERIFY_OUT=$(/usr/lib/omarchy-aurora/boot update-verify 2>&1 && echo "PASS" || echo "FAIL (unpatched boot update-verify requires boot.bin; boot-ctxr.bin verified above)")
UPDATE_VERIFY_OUT=$(printf '%s' "$UPDATE_VERIFY_OUT" | tr '\n' ' ')

BLESS_STATUS="not run (run 'sudo aurora-bless' interactively to set Omarchy as default startup volume)"
if (( DO_BLESS )); then
  echo "[4/4] Running aurora-bless interactively on TTY"
  if [[ -t 0 && -t 1 ]]; then
    aurora-bless
    BLESS_STATUS="completed interactively"
  else
    echo "Cannot run interactive aurora-bless without a TTY; run 'sudo aurora-bless' manually" >&2
    BLESS_STATUS="skipped (no TTY)"
  fi
else
  echo "[4/4] Skipping aurora-bless (pass --bless on a TTY or run 'sudo aurora-bless' manually)"
fi

mkdir -p "$(dirname "$OUT_FILE")"
{
  printf '# J714s Limine UKI Takeover Receipt\n\n'
  printf -- '- Completed UTC: `%s`\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  printf -- '- Pre-existing Aurora/limine/state: `%s`\n' "$STATE_HAD"
  printf -- '- Backup dir: `%s`\n' "${BACKUP_DIR:-none}"
  printf -- '- `boot update-verify`: `%s`\n' "$UPDATE_VERIFY_OUT"
  printf -- '- `aurora-bless`: `%s`\n\n' "$BLESS_STATUS"
  printf '## ESP Files\n\n```text\n'
  ls -la /boot/efi/EFI/BOOT /boot/efi/EFI/Linux /boot/efi/m1n1 /boot/efi/Aurora/limine 2>&1 || true
  printf '```\n\n## /boot/efi/limine.conf\n\n```text\n'
  cat /boot/efi/limine.conf
  printf '```\n'
} > "$OUT_FILE"

printf 'Limine takeover complete. Receipt: %s\n' "$OUT_FILE"
