import contextlib
import importlib.util
import io
import json
import math
import struct
import tempfile
import unittest
import wave
from pathlib import Path

ANALYZER_PATH = Path(__file__).resolve().parents[1] / 'scripts/04-analyze-3ch-mic.py'
SPEC = importlib.util.spec_from_file_location('mic_analyzer', ANALYZER_PATH)
mic_analyzer = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(mic_analyzer)


def write_pcm_wav(path: Path, nch: int, sampwidth: int, rate: int, frames: int,
                  amps: tuple[float, ...], dc: tuple[float, ...] | None = None,
                  signs: tuple[float, ...] | None = None) -> None:
    dc = dc or (0.0,) * nch
    signs = signs or (1.0,) * nch
    max_val = (1 << (sampwidth * 8 - 1)) - 1
    data = bytearray()
    for n in range(frames):
        tone = math.sin(2.0 * math.pi * 1000.0 * n / rate)
        for ch in range(nch):
            val = max(-1.0, min(1.0, dc[ch] + signs[ch] * amps[ch] * tone))
            ival = int(val * max_val)
            if sampwidth == 2:
                data += struct.pack('<h', ival)
            elif sampwidth == 4:
                data += struct.pack('<i', ival)
            elif sampwidth == 3:
                if ival < 0:
                    ival += 1 << 24
                data += bytes((ival & 0xFF, (ival >> 8) & 0xFF, (ival >> 16) & 0xFF))
    with wave.open(str(path), 'wb') as wf:
        wf.setnchannels(nch)
        wf.setsampwidth(sampwidth)
        wf.setframerate(rate)
        wf.writeframes(bytes(data))


def write_extensible_3ch_s32_wav(path: Path, rate: int, frames: int, amps: tuple[float, float, float]) -> None:
    max_val = (1 << 31) - 1
    pcm = bytearray()
    for n in range(frames):
        tone = math.sin(2.0 * math.pi * 1000.0 * n / rate)
        for ch in range(3):
            pcm += struct.pack('<i', int(amps[ch] * tone * max_val))
    fmt_chunk = struct.pack(
        '<HHIIHHHHI',
        0xFFFE, 3, rate, rate * 12, 12, 32, 22, 32, 0x7,
    ) + mic_analyzer.KSDATAFORMAT_SUBTYPE_PCM
    # Include an odd-length JUNK chunk to verify RIFF word-alignment padding (csize & 1).
    riff_body = (
        b'WAVE'
        + b'JUNK' + struct.pack('<I', 3) + b'abc\x00'
        + b'fmt ' + struct.pack('<I', len(fmt_chunk)) + fmt_chunk
        + b'data' + struct.pack('<I', len(pcm)) + bytes(pcm)
    )
    path.write_bytes(b'RIFF' + struct.pack('<I', len(riff_body)) + riff_body)


def write_float32_3ch_wav(path: Path, rate: int, frames: int, amps: tuple[float, float, float],
                          extensible: bool = False) -> None:
    pcm = bytearray()
    for n in range(frames):
        tone = math.sin(2.0 * math.pi * 1000.0 * n / rate)
        for ch in range(3):
            pcm += struct.pack('<f', amps[ch] * tone)
    if extensible:
        fmt_chunk = struct.pack(
            '<HHIIHHHHI',
            0xFFFE, 3, rate, rate * 12, 12, 32, 22, 32, 0x7,
        ) + mic_analyzer.KSDATAFORMAT_SUBTYPE_IEEE_FLOAT
    else:
        fmt_chunk = struct.pack('<HHIIHH', 0x0003, 3, rate, rate * 12, 12, 32)
    riff_body = (
        b'WAVE'
        + b'fmt ' + struct.pack('<I', len(fmt_chunk)) + fmt_chunk
        + b'data' + struct.pack('<I', len(pcm)) + bytes(pcm)
    )
    path.write_bytes(b'RIFF' + struct.pack('<I', len(riff_body)) + riff_body)


class MicAnalyzerTests(unittest.TestCase):
    def test_equal_channels_yield_equal_one_third_weights(self):
        with tempfile.TemporaryDirectory() as td:
            wav = Path(td) / 'equal.wav'
            write_pcm_wav(wav, 3, 4, 48000, 4800, (0.25, 0.25, 0.25))
            report = mic_analyzer.analyze_wav(wav)
            self.assertEqual(report['channels'], 3)
            self.assertAlmostEqual(report['j714_calibration']['aux2_to_front_rms_ratio'], 1.0, places=3)
            self.assertAlmostEqual(report['j714_calibration']['aux0_vs_aux1_db'], 0.0, places=2)
            w = report['j714_calibration']['equalized_weights']
            for k in ('gain_1_aux0', 'gain_2_aux1', 'gain_3_aux2'):
                self.assertAlmostEqual(w[k], 1 / 3, places=4)

    def test_hotter_aux2_matches_j714c_gain_reduction_and_detects_inverted_polarity(self):
        with tempfile.TemporaryDirectory() as td:
            wav = Path(td) / 'hot_aux2.wav'
            write_pcm_wav(wav, 3, 4, 48000, 4800, (0.20, 0.20, 0.354),
                          dc=(0.01, -0.01, 0.02), signs=(1.0, 1.0, -1.0))
            report = mic_analyzer.analyze_wav(wav)
            cal = report['j714_calibration']
            self.assertAlmostEqual(cal['aux2_to_front_rms_ratio'], 1.77, places=2)
            self.assertAlmostEqual(cal['equalized_weights']['gain_3_aux2'], 0.220, places=2)
            self.assertAlmostEqual(report['zero_lag_correlation']['AUX0_AUX1'], 1.0, places=3)
            self.assertAlmostEqual(report['zero_lag_correlation']['AUX0_AUX2'], -1.0, places=3)
            self.assertAlmostEqual(report['per_channel'][0]['dc_offset'], 0.01, places=3)

    def test_silence_dead_channel_and_zero_frames_do_not_crash_or_distort(self):
        with tempfile.TemporaryDirectory() as td:
            silent = Path(td) / 'silent.wav'
            write_pcm_wav(silent, 3, 2, 48000, 480, (0.0, 0.0, 0.0))
            rep = mic_analyzer.analyze_wav(silent)
            self.assertNotIn('j714_calibration', rep)
            self.assertEqual(rep['per_channel'][0]['rms_dbfs'], -144.0)

            dead_aux0 = Path(td) / 'dead_aux0.wav'
            write_pcm_wav(dead_aux0, 3, 2, 48000, 480, (0.0, 0.2, 0.2))
            self.assertNotIn('j714_calibration', mic_analyzer.analyze_wav(dead_aux0))

            empty = Path(td) / 'empty.wav'
            write_pcm_wav(empty, 3, 4, 48000, 0, (0.0, 0.0, 0.0))
            self.assertEqual(mic_analyzer.analyze_wav(empty)['frames'], 0)

    def test_24bit_truncated_and_wave_format_extensible_and_cli_json(self):
        with tempfile.TemporaryDirectory() as td:
            wav24 = Path(td) / 's24.wav'
            write_pcm_wav(wav24, 3, 3, 48000, 480, (0.5, 0.5, 0.5), signs=(1.0, -1.0, 1.0))
            # Truncate mid-frame to ensure clamp avoids IndexError / struct.error
            raw = wav24.read_bytes()
            wav24.write_bytes(raw[:-5])
            rep24 = mic_analyzer.analyze_wav(wav24)
            self.assertEqual(rep24['bit_depth'], 24)
            self.assertAlmostEqual(rep24['zero_lag_correlation']['AUX0_AUX1'], -1.0, places=3)

            ext = Path(td) / 'extensible.wav'
            write_extensible_3ch_s32_wav(ext, 48000, 480, (0.3, 0.3, 0.3))
            rep_ext = mic_analyzer.analyze_wav(ext)
            self.assertEqual(rep_ext['channels'], 3)
            self.assertEqual(rep_ext['bit_depth'], 32)
            self.assertAlmostEqual(rep_ext['j714_calibration']['aux2_to_front_rms_ratio'], 1.0, places=3)

            buf = io.StringIO()
            with contextlib.redirect_stdout(buf):
                rc = mic_analyzer.main([str(ext), '--json'])
            self.assertEqual(rc, 0)
            self.assertEqual(json.loads(buf.getvalue())['channels'], 3)

    def test_ieee_float32_and_extensible_float32_3ch_wav(self):
        with tempfile.TemporaryDirectory() as td:
            f32 = Path(td) / 'hpai_float.wav'
            write_float32_3ch_wav(f32, 48000, 4800, (0.20, 0.20, 0.40), extensible=False)
            rep = mic_analyzer.analyze_wav(f32)
            self.assertEqual(rep['channels'], 3)
            self.assertEqual(rep['bit_depth'], 32)
            self.assertAlmostEqual(rep['j714_calibration']['aux2_to_front_rms_ratio'], 2.0, places=3)
            self.assertAlmostEqual(rep['j714_calibration']['equalized_weights']['gain_3_aux2'], 0.2, places=3)

            ext_f32 = Path(td) / 'hpai_ext_float.wav'
            write_float32_3ch_wav(ext_f32, 48000, 4800, (0.25, 0.25, 0.25), extensible=True)
            rep_ext = mic_analyzer.analyze_wav(ext_f32)
            self.assertAlmostEqual(rep_ext['j714_calibration']['aux2_to_front_rms_ratio'], 1.0, places=3)


if __name__ == '__main__':
    unittest.main()
