import re
import subprocess
import unittest
from pathlib import Path
from unittest.mock import patch


ROOT = Path(__file__).resolve().parents[1]
SOURCE = (ROOT / "modules" / "speed-test.sh").read_text()
PAYLOAD = re.search(r"<<'PYEOF'\n(.*?)\nPYEOF", SOURCE, re.S)[1]


class FakeProcess:
    def __init__(self, output, returncode=0):
        self.output = output
        self.returncode = returncode

    def communicate(self, payload, timeout):
        self.payload = payload
        return self.output, b""

    def poll(self):
        return self.returncode


class SpeedTransferTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        import sys
        import types
        cls.old_surface = sys.modules.get("tv_surface")
        surface = types.ModuleType("tv_surface")
        surface.Deck = object
        sys.modules["tv_surface"] = surface
        namespace = {"__name__": "speed_test_payload"}
        exec(compile(PAYLOAD, "tv-speed-test", "exec"), namespace)
        cls.transfer = staticmethod(namespace["transfer"])
        cls.speed = staticmethod(namespace["speed"])

    @classmethod
    def tearDownClass(cls):
        import sys
        if cls.old_surface is None:
            sys.modules.pop("tv_surface", None)
        else:
            sys.modules["tv_surface"] = cls.old_surface

    def test_binary_upload_payload_and_throughput_parse(self):
        process = FakeProcess(b"0.10 0.20 0 2000000 1.20")
        with patch("subprocess.Popen", return_value=process):
            result = self.transfer(["--data-binary", "@-", "https://example.test/__up"],
                                   5, b"\0" * 2000000)
        self.assertEqual(process.payload, b"\0" * 2000000)
        self.assertEqual(result, (0.1, 0.2, 0, 2000000, 1.2))
        self.assertEqual(self.speed(result, "up"), "14.5 Mbps")

    def test_upload_excludes_pretransfer_and_download_excludes_response_latency(self):
        # Upload completes at starttransfer; download body starts later.
        metrics = (0.20, 0.21, 1000000, 1000000, 1.20)
        download_metrics = (0.20, 0.40, 1000000, 1000000, 1.20)
        self.assertEqual(self.speed(metrics, "up"), "8.0 Mbps")
        self.assertEqual(self.speed(download_metrics, "down"), "10.0 Mbps")

    def test_offline_curl_result_is_unavailable(self):
        process = FakeProcess(b"", returncode=6)
        with patch("subprocess.Popen", return_value=process):
            result = self.transfer(["https://example.test"], 5)
        self.assertIsNone(result)
        self.assertEqual(self.speed(result, "down"), "Unavailable")


if __name__ == "__main__":
    unittest.main()
