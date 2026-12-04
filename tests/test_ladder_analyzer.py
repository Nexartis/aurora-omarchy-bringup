import csv
import importlib.util
from pathlib import Path
import tempfile
import unittest

MOD_PATH = Path(__file__).resolve().parents[1] / "scripts/07-analyze-ladder-csv.py"
spec = importlib.util.spec_from_file_location("ladder_analyzer", MOD_PATH)
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)


class LadderAnalyzerTests(unittest.TestCase):
    def test_extracts_exact_metrics_across_pre_and_post_kill_windows(self):
        fieldnames = ["mono_ns", "frame", "health", "sense_delay"]
        for i in range(2):
            fieldnames += [f"g{i}", f"pmod{i}", f"tol{i}", f"tmg{i}", f"tcl{i}", f"r{i}"]
        fieldnames += ["clf0", "clf1"]

        with tempfile.TemporaryDirectory() as td:
            p = Path(td) / "ladder.csv"
            with p.open("w", newline="") as f:
                w = csv.DictWriter(f, fieldnames=fieldnames)
                w.writeheader()
                # Warm-up row with sense_delay = -1
                w.writerow({
                    "mono_ns": 1_000_000_000, "frame": 0, "health": "0x0", "sense_delay": -1,
                    "g0": 1.0, "pmod0": 0.0, "tol0": 50.0, "tmg0": 50.0, "tcl0": 30.0, "r0": 4.0,
                    "g1": 1.0, "pmod1": 0.0, "tol1": 50.0, "tmg1": 50.0, "tcl1": 30.0, "r1": 4.0,
                    "clf0": 0, "clf1": 0,
                })
                # Pre-kill window (t=+150s)
                w.writerow({
                    "mono_ns": 151_000_000_000, "frame": 100, "health": "0x0", "sense_delay": 1600,
                    "g0": 0.9886, "pmod0": 8.18, "tol0": 124.96, "tmg0": 86.75, "tcl0": 116.57, "r0": 4.41,
                    "g1": 0.8169, "pmod1": 3.08, "tol1": 138.63, "tmg1": 100.67, "tcl1": 102.09, "r1": 4.52,
                    "clf0": 1, "clf1": 1,
                })
                # Post-kill window (t=+300s)
                w.writerow({
                    "mono_ns": 301_000_000_000, "frame": 200, "health": "0x0", "sense_delay": 1664,
                    "g0": 1.0, "pmod0": 7.50, "tol0": 120.0, "tmg0": 85.0, "tcl0": 110.0, "r0": 4.61,
                    "g1": 0.90, "pmod1": 2.90, "tol1": 135.0, "tmg1": 99.0, "tcl1": 98.0, "r1": 4.55,
                    "clf0": 1, "clf1": 1,
                })

            res = mod.analyze_csv(p)
            self.assertEqual(res["records"], 3)
            self.assertEqual(res["channels"], 2)
            self.assertEqual(res["health_or"], "0x0")
            self.assertEqual(res["sense_delay_min"], 1600)
            self.assertEqual(res["sense_delay_max"], 1664)
            self.assertEqual(res["tol_max_c"], [124.96, 138.63])
            self.assertEqual(res["tcl_fresh_max_c"], [116.57, 102.09])
            self.assertEqual(res["gain_min_db"], [-0.1, -1.76])
            self.assertEqual(res["r_median_pre_kill_ohm"], [4.41, 4.52])
            self.assertEqual(res["r_median_post_kill_ohm"], [4.61, 4.55])


if __name__ == "__main__":
    unittest.main()
