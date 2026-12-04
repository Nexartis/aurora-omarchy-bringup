#!/usr/bin/env bash
# Audit-hardened live layering of signed aurora-silicon/omarchy-aurora onto
# Aurora ALARM (arch-minimal) on apple,j714s.
#
# Safeguards baked in from the 4-expert + adversarial audits & upstream issues:
#   1. Refuses chroot-mode flags (/var/lib/omarchy/image/target, building, --defer-provisioning)
#   2. Parses active [section] headers in /etc/pacman.conf so [aurora] stays first,
#      [omarchy-aurora] uses DatabaseRequired, and [omarchy] uses DatabaseOptional (omarchy-aurora#18)
#   3. Pins omarchy/maplemono-nf-cn-basic alongside omarchy-aurora/omarchy (omarchy-aurora#19)
#   4. Sets OMARCHY_PATH=/usr/share/omarchy, includes ALARM_DESKTOP, fails loud on empty pkg list
#   5. Only removes ex-vi-compat (without -Rdd) if vi is in the resolved desktop set
#   6. Seeds missing /etc/skel entries as owner using collision-safe, coreutils-9.2+-safe loop
#   7. Allows 22/tcp in ufw BEFORE and AFTER omarchy-apply-system (plus EXIT guard)
#   8. Disables limine-snapper-sync.service until Limine UKI takeover succeeds
#   9. Shadows 90-aurora-m5-lid.conf so Hyprland docked clamshell works safely
set -euo pipefail

[[ $(id -u) == 0 ]] || { echo "Run as root (sudo $0)" >&2; exit 1; }

BRIDGE_DIR=${BRIDGE_DIR:-/mnt/bridge}
OWNER_USER=${OWNER_USER:-${SUDO_USER:-}}
OUT_FILE=${OUT_FILE:-"$BRIDGE_DIR/inbox-mac/02-omarchy-layering.md"}

[[ -n $OWNER_USER && $OWNER_USER != root ]] || {
  echo "Set OWNER_USER=<non-root-owner> or run via sudo from the owner account" >&2
  exit 1
}
OWNER_HOME=$(getent passwd "$OWNER_USER" | cut -d: -f6)
OWNER_UID=$(id -u "$OWNER_USER")
(( OWNER_UID >= 1000 )) || { echo "Owner UID must be >= 1000 (got $OWNER_UID)" >&2; exit 1; }
[[ -d $OWNER_HOME ]] || { echo "Owner home $OWNER_HOME does not exist" >&2; exit 1; }

# Guard 1: never run in chroot/image-build mode on a live host.
for forbidden in /var/lib/omarchy/image/target /var/lib/omarchy-aurora/building; do
  if [[ -e $forbidden ]]; then
    echo "Refusing live layering while $forbidden exists" >&2
    exit 1
  fi
done

KEYS_DIR="$BRIDGE_DIR/artifacts/keys"
SELECTOR="$BRIDGE_DIR/artifacts/select-desktop-packages.py"
PROVIDERS_JSON="$BRIDGE_DIR/artifacts/alarm-providers.json"
for req in "$KEYS_DIR/omarchy.asc" "$KEYS_DIR/aurora-alarm.asc" "$KEYS_DIR/alarm-fingerprint.txt" "$SELECTOR" "$PROVIDERS_JSON"; do
  [[ -r $req ]] || { echo "Missing staged artifact: $req" >&2; exit 1; }
done

ensure_ssh_ufw() {
  if command -v ufw >/dev/null 2>&1; then
    ufw allow 22/tcp >/dev/null 2>&1 || true
  fi
}
trap ensure_ssh_ufw EXIT

echo "[1/9] Importing and locally signing Omarchy & Aurora ALARM pacman keys"
pacman-key --add "$KEYS_DIR/omarchy.asc"
pacman-key --lsign-key 40DFB630FF42BCFFB047046CF0134EE680CAC571
pacman-key --add "$KEYS_DIR/aurora-alarm.asc"
AURORA_FP=$(tr -d '[:space:]' < "$KEYS_DIR/alarm-fingerprint.txt")
[[ -n $AURORA_FP ]] || { echo "Empty alarm-fingerprint.txt" >&2; exit 1; }
pacman-key --lsign-key "$AURORA_FP"

echo "[2/9] Configuring [omarchy-aurora] and [omarchy] immediately after [aurora]"
[[ -e /etc/pacman.conf.pre-omarchy ]] || cp -a /etc/pacman.conf /etc/pacman.conf.pre-omarchy
python3 - /etc/pacman.conf <<'PY'
from pathlib import Path
import re
import sys

p = Path(sys.argv[1])
lines = p.read_text().splitlines(keepends=True)
header_re = re.compile(r'^\s*\[([^\]]+)\]\s*$')

sections = []
current_name = None
current_lines = []
for line in lines:
    m = header_re.match(line)
    if m:
        sections.append((current_name, current_lines))
        current_name = m.group(1).strip()
        current_lines = [line]
    else:
        current_lines.append(line)
sections.append((current_name, current_lines))

if not any(name == 'aurora' for name, _ in sections):
    raise SystemExit('Expected active [aurora] repository in /etc/pacman.conf')

# Remove any prior [omarchy-aurora] / [omarchy] sections to guarantee clean ordering & SigLevel.
filtered = [(name, body) for name, body in sections if name not in ('omarchy-aurora', 'omarchy')]

omarchy_aurora_sec = ('omarchy-aurora', [
    '\n',
    '[omarchy-aurora]\n',
    'SigLevel = Required DatabaseRequired\n',
    'Server = https://aurorasilicon.org/omarchy-aurora/testing/$arch\n',
])
omarchy_sec = ('omarchy', [
    '\n',
    '[omarchy]\n',
    'SigLevel = Required DatabaseOptional\n',
    'Server = https://pkgs.omarchy.org/edge/$arch\n',
])

out = []
for name, body in filtered:
    out.extend(body)
    if name == 'aurora':
        out.extend(omarchy_aurora_sec[1])
        out.extend(omarchy_sec[1])

p.write_text(''.join(out))
print('Updated /etc/pacman.conf ([aurora] -> [omarchy-aurora] -> [omarchy])')
PY

echo "[3/9] Syncing system and installing signed omarchy-aurora overlay + maplemono-nf-cn-basic"
OMARCHY_ALLOW_DIRECT_PACMAN=1 pacman -Syu --noconfirm
pacman -S --needed --noconfirm omarchy-aurora/omarchy-settings
# Pin omarchy/maplemono-nf-cn-basic here so sway's virtual ttf-font dependency
# does not select conflicting maplemono-nf-cn (aurora-silicon/omarchy-aurora#19).
pacman -S --needed --noconfirm \
  omarchy-aurora/omarchy \
  omarchy-aurora/omarchy-mac \
  omarchy-aurora/omarchy-aurora \
  omarchy/maplemono-nf-cn-basic

echo "[4/9] Resolving Apple Silicon desktop package list through select-desktop-packages.py"
DESKTOP_PKGS_RAW=$(
  OMARCHY_PATH=/usr/share/omarchy python3 - "$SELECTOR" "$PROVIDERS_JSON" <<'PY'
import importlib.util, json, os, subprocess, sys
from pathlib import Path

spec = importlib.util.spec_from_file_location('sdp', sys.argv[1])
sdp = importlib.util.module_from_spec(spec)
spec.loader.exec_module(sdp)

env = dict(os.environ, OMARCHY_PATH='/usr/share/omarchy')
defaults = subprocess.check_output(['omarchy-pkg-defaults', 'aarch64-apple'], text=True, env=env).split()
defaults += sorted(getattr(sdp, 'ALARM_DESKTOP', ()))
aurora_pkgs = set(subprocess.check_output(['pacman', '-Slq', 'aurora'], text=True).split())
providers = json.loads(Path(sys.argv[2]).read_text())['providers']

selected, _ = sdp.targets(defaults, aurora_pkgs, providers)
if not selected:
    raise SystemExit('select-desktop-packages returned empty package list')
for pkg in selected:
    print(pkg)
PY
)
[[ -n $DESKTOP_PKGS_RAW ]] || { echo "No desktop packages resolved" >&2; exit 1; }
mapfile -t DESKTOP_PKGS <<< "$DESKTOP_PKGS_RAW"
(( ${#DESKTOP_PKGS[@]} > 0 )) || { echo "No desktop packages resolved" >&2; exit 1; }

# Only remove ex-vi-compat if vi is actually requested in DESKTOP_PKGS.
if printf '%s\n' "${DESKTOP_PKGS[@]}" | grep -Fxq vi; then
  if pacman -Qq ex-vi-compat &>/dev/null; then
    pacman -R --noconfirm ex-vi-compat
  fi
fi

QA_PKGS=(
  aurora/aurora-diag aurora/aurora-omarchy-polkit
  vulkan-tools mesa-utils libva-utils v4l-utils libdrm wayland-utils
  iw smartmontools usbutils pciutils dtc ethtool cpupower
  shfmt python-pytest strace
)

echo "[5/9] Installing resolved desktop packages (${#DESKTOP_PKGS[@]} + snapper foot) and available QA tools"
pacman -S --needed --noconfirm "${DESKTOP_PKGS[@]}" snapper foot
avail_qa=()
for pkg in "${QA_PKGS[@]}"; do
  if pacman -Si "$pkg" &>/dev/null; then
    avail_qa+=("$pkg")
  else
    echo "Skipping unavailable optional QA package: $pkg"
  fi
done
(( ${#avail_qa[@]} == 0 )) || pacman -S --needed --noconfirm "${avail_qa[@]}"
# Pre-seed SSH rule before firewall.sh runs inside omarchy-apply-system.
ensure_ssh_ufw

echo "[6/9] Seeding missing /etc/skel entries into $OWNER_HOME (preserving existing dotfiles)"
runuser -u "$OWNER_USER" -- bash -euo pipefail -c '
  skel=$1 dst=$2
  while IFS= read -r -d "" rel; do
    rel=${rel#./}
    parent=$dst/$rel; parent=${parent%/*}
    if [[ -d $skel/$rel && ! -L $skel/$rel ]]; then
      [[ -e $dst/$rel || -L $dst/$rel || ! -d $parent ]] || mkdir "$dst/$rel"
    elif [[ ! -e $dst/$rel && ! -L $dst/$rel && -d $parent ]]; then
      cp -pP "$skel/$rel" "$dst/$rel"
    fi
  done < <(cd "$skel" && find . -mindepth 1 -print0)
' _ /etc/skel "$OWNER_HOME"
[[ -f $OWNER_HOME/.config/hypr/hyprland.lua ]] || {
  echo "Expected $OWNER_HOME/.config/hypr/hyprland.lua after /etc/skel seed" >&2
  exit 1
}

echo "[7/9] Applying Omarchy system and user configuration live (no --defer-provisioning)"
OMARCHY_PATH=/usr/share/omarchy omarchy-apply-system --install-user "$OWNER_USER" --first-install
ensure_ssh_ufw
# Keep limine-snapper-sync disabled until Limine UKI takeover succeeds (omarchy-aurora#15).
systemctl disable --now limine-snapper-sync.service 2>/dev/null || true
omarchy-system-login "$OWNER_USER"
runuser -u "$OWNER_USER" -- env HOME="$OWNER_HOME" USER="$OWNER_USER" LOGNAME="$OWNER_USER" \
  OMARCHY_PATH=/usr/share/omarchy omarchy-provision-user --first-install

echo "[8/9] Shadowing 90-aurora-m5-lid.conf, deduping /etc/fstab, and unpinning Wi-Fi interface names"
install -d -m 0755 /etc/systemd/logind.conf.d
cat > /etc/systemd/logind.conf.d/90-aurora-m5-lid.conf <<'EOF'
# Installed for J714s Omarchy bring-up: overrides /run/systemd/logind.conf.d/90-aurora-m5-lid.conf
# so Hyprland docked clamshell works via omarchy-system-lid-inhibit while undocked
# lid close on battery or AC still suspends (protected by 50-aurora-m5-rtc-safety).
[Login]
HandleLidSwitch=suspend
HandleLidSwitchExternalPower=suspend
HandleLidSwitchDocked=ignore
EOF

# Remove any duplicate /mnt/bridge lines in /etc/fstab so systemd-fstab-generator stays clean.
if [[ -r /etc/fstab ]] && (( $(grep -cE '^[[:space:]]*[^#].*[[:space:]]/mnt/bridge([[:space:]]|$)' /etc/fstab || true) > 1 )); then
  awk '!(($0 ~ /^[[:space:]]*[^#].*[[:space:]]\/mnt\/bridge([[:space:]]|$)/) && seen_bridge++)' /etc/fstab > /etc/fstab.omarchy-dedupe
  chmod --reference=/etc/fstab /etc/fstab.omarchy-dedupe
  mv /etc/fstab.omarchy-dedupe /etc/fstab
  systemctl daemon-reload
  echo "Deduplicated /mnt/bridge entries in /etc/fstab"
fi

# iwd-aurora installs 80-iwd.link, which renames wlp1s0f0 -> wlan0 on the next boot.
# Clear connection.interface-name on saved Wi-Fi profiles so autoconnect survives the rename.
if command -v nmcli >/dev/null 2>&1; then
  while IFS=: read -r uuid type; do
    [[ $type == 802-11-wireless && -n $uuid ]] || continue
    ifname=$(nmcli -g connection.interface-name connection show uuid "$uuid" 2>/dev/null || true)
    if [[ -n $ifname ]]; then
      nmcli connection modify uuid "$uuid" connection.interface-name "" 2>/dev/null || true
      echo "Unpinned Wi-Fi profile $uuid from interface $ifname (survives wlp1s0f0 -> wlan0 rename)"
    fi
  done < <(nmcli -t -f UUID,TYPE connection show 2>/dev/null || true)
fi

echo "[9/9] Enabling greetd + graphical.target and writing receipt"
systemctl enable greetd.service
systemctl set-default graphical.target

mkdir -p "$(dirname "$OUT_FILE")"
{
  printf '# J714s Omarchy Live Layering Receipt\n\n'
  printf -- '- Completed UTC: `%s`\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  printf -- '- Owner: `%s` (`%s`)\n' "$OWNER_USER" "$OWNER_HOME"
  printf -- '- Platform: `%s`\n' "$(omarchy-hw-platform 2>&1 || true)"
  printf -- '- Hyprland config present: `%s`\n' "$(ls -l "$OWNER_HOME/.config/hypr/hyprland.lua")"
  printf -- '- UFW status:\n\n```text\n%s\n```\n' "$(ufw status 2>&1 || true)"
  printf -- '- Omarchy packages:\n\n```text\n%s\n```\n' "$(pacman -Q omarchy omarchy-settings omarchy-mac omarchy-aurora maplemono-nf-cn-basic 2>&1 || true)"
} > "$OUT_FILE"

printf 'Omarchy live layering complete. Receipt: %s\nReboot to verify Hyprland + Wi-Fi + SSH before running 03-limine-takeover-safe.sh.\n' "$OUT_FILE"
