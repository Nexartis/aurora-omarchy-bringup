# Aurora Silicon → Omarchy Bring-Up & Hardware Qualification Kit

> [Interactive Showcase](https://nexartis.github.io/aurora-omarchy-bringup/) · [Nexartis Open Source](https://nexartis.github.io/)

A zero-dependency bring-up and hardware verification toolkit for bringing up new Apple Silicon Macs (M4/M5 and future generations) from Aurora ALARM to Omarchy Linux, collecting structured receipts across a shared macOS ↔ Linux ExFAT bridge partition (`OMARCHY-BRG`).

Battle-tested end-to-end on MacBook Pro 14-inch (M5 Pro, `Mac17,9`, `apple,j714s`, `T6050`).

## Why This Exists

- `omarchy-mac-pkgs`'s `mac-check` validates already-supported `omarchy-mac-installer` installs (and assumes `omarchy-mac-boot` + legacy `speakersafetyd`).
- `aurora-diag` dumps point-in-time hardware JSON telemetry.
- This toolkit fills the bring-up gap on brand-new Macs before official installer support lands: cross-OS handoff state, live ALARM → Omarchy layering, safe Limine UKI takeover, 1-screen triage, 3-channel mic array calibration, hardware GPU / deep sleep / Touch ID verification, safe `speakerguardd v2` speaker qualification ladders, and public-safe receipt sanitization.

## Layout

| Path | Purpose |
|---|---|
| `run.sh` | Dual-mode interactive TUI & deterministic CLI runner (`triage`, `baseline`, `layer`, `limine`, `audio`, `mic`, `peripherals`, `sos`, `done`) |
| `profiles/j714s.conf` | Optional advisory profile for `apple,j714s` (auto-discovery is used on any other Mac) |
| `scripts/01-collect-alarm-baseline.sh` | Bare-metal Aurora ALARM baseline receipt |
| `scripts/02-layer-omarchy-live.sh` | Safe live Omarchy layering onto ALARM |
| `scripts/03-limine-takeover-safe.sh` | Safe Limine UKI takeover with pre-flight guards |
| `scripts/04-verify-audio-and-mic.sh` | ALSA, UCM2, `speakerguardd v2`, 6-amp fault check & raw 3-ch mic capture |
| `scripts/04-analyze-3ch-mic.py` | Zero-dependency 3-ch `FLOAT_LE` / `WAVE_FORMAT_EXTENSIBLE` RMS, polarity & equalizer analyzer |
| `scripts/05-verify-boot-and-peripherals.sh` | Initramfs modules, Touch ID/SEP, GPU & USB4/Thunderbolt checks |
| `scripts/06-verify-gpu-sleep-touchid.sh` | Hardware GPU (`aurora` / Borealis / Zink / `vkcube`), Stage 2 commit, committed deep sleep (`s2idle [deep]`), and Touch ID persistence verifier |
| `scripts/07-speakerguardd-ladder.sh` | Safe 420 s protected playback ladder (`0.30 / 0.60 / 1.00` + supervisor `SIGKILL` failover) with mandatory pre/post amp-fault gates |
| `scripts/07-analyze-ladder-csv.py` | Extracts exact `speakerguardd` `gate.json` `playback_rows` metrics from `engine-watch` CSV + mic WAV |
| `scripts/sanitize-receipt.py` | Strips hostnames, private IPs, MACs, SSIDs, serials/ECIDs before publishing receipts |
| `tests/` | Unit tests for the 3-ch mic analyzer, `speakerguardd` CSV analyzer, and receipt sanitizer |

## Quick Start

```bash
# 1. Interactive TUI (on an Apple Silicon Mac booted into Aurora ALARM or Omarchy)
sudo ./run.sh

# 2. Or deterministic CLI subcommands
sudo ./run.sh triage
sudo ./run.sh baseline
sudo ./run.sh audio
./scripts/06-verify-gpu-sleep-touchid.sh
sudo TARGET_USER="$USER" ./scripts/07-speakerguardd-ladder.sh
python3 ./scripts/sanitize-receipt.py receipt.md -o receipt-public.md
```

## Safety Rules

- **Never bypass speaker protection:** `07-speakerguardd-ladder.sh` hard-aborts unless `speakerguardd-v2.service` is active, `/run/speakerguardd-graph/speakerguardd-owns-speakers` exists, and every amp's `Amp Fault Status` reads `0,0,0`.
- **Never publish private identifiers:** Always run `scripts/sanitize-receipt.py` before sharing receipts publicly.

## Running Tests

```bash
python3 -m unittest discover -s tests -v
bash -n run.sh scripts/*.sh
```

## License

MIT — see [LICENSE](LICENSE).
