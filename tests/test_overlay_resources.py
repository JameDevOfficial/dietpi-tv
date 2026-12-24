import re
import sys
import types
import unittest
from pathlib import Path
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[1]
SOURCE = (ROOT / "modules" / "control-overlay.sh").read_text()
PAYLOAD = re.search(
    r"cat > /usr/local/bin/tv-overlay\.py << 'PYEOF'\n(.*?)\nPYEOF",
    SOURCE,
    re.DOTALL,
)
if PAYLOAD is None:
    raise RuntimeError("Could not locate the control overlay Python heredoc")

fake_tk = types.ModuleType("tkinter")
fake_tk.__dict__["Tk"] = type("Tk", (), {})
fake_tk.__dict__["Canvas"] = object
fake_ui = types.ModuleType("tv_ui")
for name in (
    "AMBER",
    "BG_CANVAS",
    "BG_CARD",
    "BG_FOCUS",
    "BORDER_SUB",
    "IVORY",
    "STONE",
):
    setattr(fake_ui, name, name)
with patch.dict(sys.modules, {"tkinter": fake_tk, "tv_ui": fake_ui}):
    OVERLAY = types.ModuleType("control_overlay_test")
    exec(compile(PAYLOAD.group(1), "tv-overlay.py", "exec"), OVERLAY.__dict__)


class OverlayResourceTests(unittest.TestCase):
    def test_cpu_counter_parser_and_interval_usage(self):
        previous = OVERLAY.parse_cpu_counters("cpu 100 20 50 800 10 0 0 20 5 1\n")
        current = OVERLAY.parse_cpu_counters("cpu 130 20 55 820 10 2 1 22 5 1\n")
        self.assertEqual(previous, (1000, 810))
        self.assertEqual(current, (1060, 830))
        self.assertAlmostEqual(
            OVERLAY.calculate_cpu_percent(previous, current), 100.0 * 40 / 60
        )
        self.assertIsNone(OVERLAY.parse_cpu_counters("cpu 1 2 nope 4\n"))
        self.assertIsNone(OVERLAY.calculate_cpu_percent(previous, None))
        self.assertIsNone(OVERLAY.calculate_cpu_percent(previous, previous))

    def test_memory_parser_uses_available_memory_and_fallback(self):
        meminfo = "MemTotal: 4096000 kB\nMemAvailable: 1024000 kB\n"
        self.assertEqual(OVERLAY.parse_memory_usage(meminfo), (3072000, 4096000))
        fallback = (
            "MemTotal: 2000 kB\nMemFree: 500 kB\nBuffers: 100 kB\nCached: 200 kB\n"
        )
        self.assertEqual(OVERLAY.parse_memory_usage(fallback), (1200, 2000))
        self.assertIsNone(OVERLAY.parse_memory_usage("MemTotal: invalid kB\n"))

    def test_temperature_parser_and_missing_metric_format(self):
        self.assertEqual(OVERLAY.parse_soc_temperature("52000\n"), 52.0)
        self.assertIsNone(OVERLAY.parse_soc_temperature("not-a-temperature"))
        self.assertIsNone(OVERLAY.parse_soc_temperature("999999999"))
        self.assertEqual(
            OVERLAY.format_resource_stats(100.0 * 40 / 60, (3072000, 4096000), 52.0),
            "CPU 67%   •   RAM 2.9/3.9 GiB   •   SoC 52.0°C",
        )
        self.assertEqual(
            OVERLAY.format_resource_stats(None, None, None),
            "CPU N/A   •   RAM N/A   •   SoC N/A",
        )

    def test_unavailable_system_files_report_missing_values(self):
        self.assertIsNone(OVERLAY.read_cpu_counters("/missing/proc-stat"))
        self.assertIsNone(OVERLAY.read_memory_usage("/missing/meminfo"))
        self.assertIsNone(OVERLAY.read_soc_temperature("/missing/thermal"))


if __name__ == "__main__":
    unittest.main()
