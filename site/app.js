// SPDX-License-Identifier: MIT

(() => {
	const stages = {
		'01': {
			tag: 'Stage 01',
			file: 'scripts/01-collect-alarm-baseline.sh',
			title: 'Capture bare-metal Aurora ALARM baseline receipt',
			desc: 'Inventories CPU core counts, devicetree compatible IDs (e.g., apple,j714s / T6050), ALSA/amp bindings, and partition UUIDs across the shared OMARCHY-BRG ExFAT partition before modifying the OS.'
		},
		'02': {
			tag: 'Stage 02',
			file: 'scripts/02-layer-omarchy-live.sh',
			title: 'Layer Omarchy cleanly onto Aurora ALARM',
			desc: 'Applies live Omarchy system packages and Wayland configuration on top of a running Aurora ALARM base without breaking macOS dual-boot containers.'
		},
		'03': {
			tag: 'Stage 03',
			file: 'scripts/03-limine-takeover-safe.sh',
			title: 'Fail-safe Limine UKI takeover with EXIT rollback',
			desc: 'Snapshots /boot/efi/Aurora/limine/state and registers an EXIT rollback trap so partial ESP writes revert cleanly.'
		},
		'04': {
			tag: 'Stage 04',
			file: 'scripts/04-verify-audio-and-mic.sh + 04-analyze-3ch-mic.py',
			title: 'Verify UCM2, ALSA amps & 3-channel microphone array',
			desc: 'Captures raw 3-channel FLOAT_LE / WAVE_FORMAT_EXTENSIBLE audio and computes per-channel RMS, polarity, and equalizer balance.'
		},
		'05': {
			tag: 'Stage 05',
			file: 'scripts/05-verify-boot-and-peripherals.sh',
			title: 'Validate initramfs, SEP, Wi-Fi & Thunderbolt',
			desc: 'Confirms initramfs modules, Touch ID/SEP firmware, centauri Wi-Fi, and USB4/Thunderbolt controller enumeration.'
		},
		'06': {
			tag: 'Stage 06',
			file: 'scripts/06-verify-gpu-sleep-touchid.sh',
			title: 'Qualify GPU rendering, committed deep sleep & Touch ID',
			desc: 'Exercises aurora/Borealis/Zink vkcube graphics, verifies s2idle deep sleep transitions, and confirms Touch ID persistence.'
		},
		'07': {
			tag: 'Stage 07',
			file: 'scripts/07-speakerguardd-ladder.sh + sanitize-receipt.py',
			title: 'Run 420s protected speaker ladder & sanitize receipts',
			desc: 'Steps 0.30 / 0.60 / 1.00 playback levels with 270s SIGKILL supervisor failover verification and mandatory 0,0,0 Amp Fault gates, then redacts secrets.'
		}
	};

	const fEl = document.getElementById('stage-file');
	const tTag = document.getElementById('stage-tag');
	const tEl = document.getElementById('stage-title');
	const dEl = document.getElementById('stage-desc');

	document.querySelectorAll('[data-stage]').forEach((btn) => {
		btn.addEventListener('click', () => {
			const id = btn.getAttribute('data-stage');
			if (!id || !(id in stages)) return;
			const s = stages[id];
			if (fEl) fEl.textContent = s.file;
			if (tTag) tTag.textContent = s.tag;
			if (tEl) tEl.textContent = s.title;
			if (dEl) dEl.textContent = s.desc;
			document.querySelectorAll('[data-stage]').forEach((b) => {
				const active = b === btn;
				b.classList.toggle('is-active', active);
				b.setAttribute('aria-selected', String(active));
			});
		});
	});

	document.querySelectorAll('[data-copy-target]').forEach((btn) => {
		btn.addEventListener('click', async () => {
			const id = btn.getAttribute('data-copy-target');
			const el = id ? document.getElementById(id) : null;
			if (!el) return;
			try {
				await navigator.clipboard.writeText(el.textContent?.trim() || '');
				const prev = btn.textContent;
				btn.textContent = 'Copied';
				setTimeout(() => {
					btn.textContent = prev || 'Copy';
				}, 1500);
			} catch {
				// Ignore clipboard restrictions
			}
		});
	});
})();
