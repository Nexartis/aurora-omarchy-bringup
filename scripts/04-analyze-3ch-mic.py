#!/usr/bin/env python3
"""Analyze a raw multi-channel 48 kHz WAV recording from AppleJ714HPAI (hw:AppleJ714HPAI,0).

Supports standard PCM WAV (format 1), IEEE 754 float WAV (format 3, used natively
by AppleJ714HPAI via arecord -f FLOAT_LE), and WAVE_FORMAT_EXTENSIBLE (0xFFFE,
common in >2-channel 32-bit files from pw-record/ffmpeg/sox), handles truncated
files gracefully, computes per-channel DC offset, RMS dBFS, peak dBFS, clipping
count, pairwise zero-lag Pearson correlation (polarity check), and AUX2-vs-Front
calibration weights using unrounded RMS values.
"""
from __future__ import annotations

import argparse
import json
import math
import struct
import sys
from pathlib import Path

KSDATAFORMAT_SUBTYPE_PCM = bytes.fromhex('0100000000001000800000aa00389b71')
KSDATAFORMAT_SUBTYPE_IEEE_FLOAT = bytes.fromhex('0300000000001000800000aa00389b71')


def _read_riff_pcm(path: Path) -> tuple[int, int, int, bool, bytes]:
    """Parse RIFF/WAVE directly for PCM (0x0001), IEEE float (0x0003), and EXTENSIBLE (0xFFFE)."""
    data = path.read_bytes()
    if len(data) < 12 or data[0:4] != b'RIFF' or data[8:12] != b'WAVE':
        raise ValueError('Not a RIFF/WAVE file')
    pos = 12
    nch = rate = sampwidth = None
    is_float = False
    audio = b''
    while pos + 8 <= len(data):
        cid = data[pos:pos + 4]
        csize = struct.unpack_from('<I', data, pos + 4)[0]
        pos += 8
        chunk = data[pos:pos + csize]
        pos += csize + (csize & 1)
        if cid == b'fmt ':
            if len(chunk) < 16:
                raise ValueError('Truncated fmt chunk')
            fmt_tag, nch, rate, _, _, bits = struct.unpack_from('<HHIIHH', chunk, 0)
            if fmt_tag == 0xFFFE:
                if len(chunk) < 40:
                    raise ValueError('Truncated WAVE_FORMAT_EXTENSIBLE fmt chunk')
                subtype = chunk[24:40]
                if subtype == KSDATAFORMAT_SUBTYPE_PCM:
                    is_float = False
                elif subtype == KSDATAFORMAT_SUBTYPE_IEEE_FLOAT:
                    is_float = True
                else:
                    raise ValueError('Unsupported WAVE_FORMAT_EXTENSIBLE subtype (expected PCM or IEEE float)')
                cb_size, valid_bits = struct.unpack_from('<HH', chunk, 16)
                if cb_size < 22 or valid_bits > bits:
                    raise ValueError(f'Invalid WAVE_FORMAT_EXTENSIBLE header (cbSize={cb_size}, validBits={valid_bits})')
            elif fmt_tag == 0x0001:
                is_float = False
            elif fmt_tag == 0x0003:
                is_float = True
            else:
                raise ValueError(f'Unsupported WAV format tag: {fmt_tag:#x}')
            if is_float:
                if bits not in (32, 64):
                    raise ValueError(f'Unsupported IEEE float bit depth: {bits}')
            elif bits not in (16, 24, 32):
                raise ValueError(f'Unsupported PCM bit depth: {bits}')
            sampwidth = bits // 8
        elif cid == b'data':
            audio = chunk
    if nch is None or rate is None or sampwidth is None:
        raise ValueError('Missing fmt chunk in WAV file')
    return nch, sampwidth, rate, is_float, audio


def read_wav_channels(path: Path) -> tuple[int, int, list[list[float]]]:
    nch, sampwidth, framerate, is_float, raw = _read_riff_pcm(path)

    if nch < 1:
        raise ValueError(f'Invalid channel count: {nch}')
    frame_bytes = nch * sampwidth
    actual_frames = len(raw) // frame_bytes if frame_bytes > 0 else 0
    raw = raw[:actual_frames * frame_bytes]

    channels: list[list[float]] = [[] for _ in range(nch)]
    if actual_frames == 0:
        return framerate, sampwidth * 8, channels

    if is_float:
        scale = 1.0
        fmt_char = 'f' if sampwidth == 4 else 'd'
        raw_samples = struct.unpack(f'<{actual_frames * nch}{fmt_char}', raw)
        samples = [s if math.isfinite(s) else 0.0 for s in raw_samples]
    elif sampwidth == 2:
        scale = float(1 << 15)
        samples = struct.unpack(f'<{actual_frames * nch}h', raw)
    elif sampwidth == 4:
        scale = float(1 << 31)
        samples = struct.unpack(f'<{actual_frames * nch}i', raw)
    elif sampwidth == 3:
        scale = float(1 << 23)
        samples = []
        for i in range(0, len(raw), 3):
            val = raw[i] | (raw[i + 1] << 8) | (raw[i + 2] << 16)
            if val & 0x800000:
                val -= 0x1000000
            samples.append(val)
    else:
        raise ValueError(f'Unsupported WAV sample width: {sampwidth} bytes')

    for idx, sample in enumerate(samples):
        channels[idx % nch].append(sample / scale)
    return framerate, sampwidth * 8, channels


def dbfs(value: float) -> float:
    if value <= 0.0:
        return -144.0
    return 20.0 * math.log10(value)


def pearson_zero_lag(xs: list[float], ys: list[float]) -> float:
    n = min(len(xs), len(ys))
    if n == 0:
        return 0.0
    if len(xs) != n:
        xs = xs[:n]
    if len(ys) != n:
        ys = ys[:n]
    mx = sum(xs) / n
    my = sum(ys) / n
    num = 0.0
    dx2 = 0.0
    dy2 = 0.0
    for x, y in zip(xs, ys):
        dx = x - mx
        dy = y - my
        num += dx * dy
        dx2 += dx * dx
        dy2 += dy * dy
    denom = math.sqrt(dx2 * dy2)
    return num / denom if denom > 0.0 else 0.0


def analyze_wav(path: Path) -> dict:
    rate, bits, channels = read_wav_channels(path)
    nframes = len(channels[0]) if channels else 0
    per_channel = []
    raw_rms: list[float] = []
    for idx, ch in enumerate(channels):
        n = len(ch)
        mean = sum(ch) / n if n else 0.0
        ac_sq = sum((s - mean) ** 2 for s in ch)
        rms = math.sqrt(ac_sq / n) if n else 0.0
        peak = max((abs(s) for s in ch), default=0.0)
        clipped = sum(1 for s in ch if abs(s) >= 0.999)
        raw_rms.append(rms)
        per_channel.append({
            'channel': idx,
            'name': f'AUX{idx}',
            'dc_offset': round(mean, 7),
            'rms_linear': round(rms, 7),
            'rms_dbfs': round(dbfs(rms), 2),
            'peak_dbfs': round(dbfs(peak), 2),
            'clipped_samples': clipped,
        })

    correlations = {}
    for i in range(len(channels)):
        for j in range(i + 1, len(channels)):
            correlations[f'AUX{i}_AUX{j}'] = round(pearson_zero_lag(channels[i], channels[j]), 4)

    result = {
        'file': str(path),
        'sample_rate_hz': rate,
        'bit_depth': bits,
        'channels': len(channels),
        'frames': nframes,
        'duration_s': round(nframes / rate, 3) if rate else 0.0,
        'per_channel': per_channel,
        'zero_lag_correlation': correlations,
    }

    if len(raw_rms) >= 3 and min(raw_rms[0], raw_rms[1], raw_rms[2]) > 0.0:
        rms0, rms1, rms2 = raw_rms[0], raw_rms[1], raw_rms[2]
        front_avg = 0.5 * (rms0 + rms1)
        ratio = rms2 / front_avg
        # Equal-contribution mixer weights w0=w1=w, w2=w/ratio with w0+w1+w2=1:
        w_front = ratio / (2.0 * ratio + 1.0)
        w_aux2 = 1.0 / (2.0 * ratio + 1.0)
        result['j714_calibration'] = {
            'aux0_vs_aux1_db': round(dbfs(rms0 / rms1), 2),
            'aux2_to_front_rms_ratio': round(ratio, 4),
            'aux2_vs_front_db': round(dbfs(ratio), 2),
            'equalized_weights': {
                'gain_1_aux0': round(w_front, 6),
                'gain_2_aux1': round(w_front, 6),
                'gain_3_aux2': round(w_aux2, 6),
            },
        }
    return result


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('wav', type=Path, help='Path to multi-channel WAV recording')
    parser.add_argument('--json', action='store_true', help='Output JSON')
    args = parser.parse_args(argv)
    report = analyze_wav(args.wav)
    if args.json:
        print(json.dumps(report, indent=2))
    else:
        print(f"File: {report['file']} ({report['channels']}ch, {report['sample_rate_hz']} Hz, "
              f"{report['bit_depth']}-bit, {report['duration_s']} s)")
        for ch in report['per_channel']:
            print(f"  {ch['name']}: RMS={ch['rms_dbfs']:6.2f} dBFS  Peak={ch['peak_dbfs']:6.2f} dBFS  "
                  f"DC={ch['dc_offset']:+.6f}  Clip={ch['clipped_samples']}")
        print(f"  Correlations: {report['zero_lag_correlation']}")
        if 'j714_calibration' in report:
            cal = report['j714_calibration']
            w = cal['equalized_weights']
            print(f"  AUX0/AUX1 delta: {cal['aux0_vs_aux1_db']:+.2f} dB  "
                  f"AUX2/Front ratio: {cal['aux2_to_front_rms_ratio']:.4f} ({cal['aux2_vs_front_db']:+.2f} dB)")
            print(f"  Equalized mixer gains: Gain1={w['gain_1_aux0']:.6f}, "
                  f"Gain2={w['gain_2_aux1']:.6f}, Gain3={w['gain_3_aux2']:.6f}")
    return 0


if __name__ == '__main__':
    sys.exit(main())
