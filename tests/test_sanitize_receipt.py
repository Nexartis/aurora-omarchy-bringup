import importlib.util
from pathlib import Path
import unittest

MOD_PATH = Path(__file__).resolve().parents[1] / "scripts/sanitize-receipt.py"
spec = importlib.util.spec_from_file_location("sanitize_receipt", MOD_PATH)
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)


class SanitizeReceiptTests(unittest.TestCase):
    def test_redacts_hostname_ips_mac_serial_ssid_and_prohibited_suffix(self):
        sample = (
            "Linux myhost 7.3.0-1-51-ARCH\n"
            "Dec 04 06:34:13 myhost kernel: wlan0 192.168.1.28/24 2605:59c8:32fc:4508::1\n"
            "wlan0   wifi   connected   MyHomeWiFi\n"
            "Serial Number: C02ABCDEF123\n"
            "ECID=0x0011223344556677\n"
            "MAC aa:bb:cc:dd:ee:ff\n"
            "driverInfo = Mesa 26.3.0-devel (git-d1c183b2c3), Borealis, derived from Honeykrisp\n"
        )
        out = mod.sanitize_text(sample, hostname="myhost", replacement_host="j714s", extra_ssids=["MyHomeWiFi"])
        self.assertNotIn("myhost", out)
        self.assertIn("Linux j714s", out)
        self.assertIn("Dec 04 06:34:13 j714s kernel:", out)
        self.assertNotIn("192.168.1.28", out)
        self.assertNotIn("2605:59c8", out)
        self.assertNotIn("MyHomeWiFi", out)
        self.assertNotIn("C02ABCDEF123", out)
        self.assertNotIn("0x0011223344556677", out)
        self.assertNotIn("aa:bb:cc:dd:ee:ff", out)
        self.assertNotIn("Honeykrisp", out)
        self.assertIn("Borealis", out)


if __name__ == "__main__":
    unittest.main()
