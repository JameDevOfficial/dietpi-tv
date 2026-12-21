import copy
import re
import sys
import types
import unittest
from pathlib import Path
from unittest.mock import patch

import numpy as np

ROOT = Path(__file__).resolve().parents[1]
SOURCE = (ROOT / "modules" / "nanoleaf.sh").read_text()
PAYLOAD = re.search(
    r"cat > /usr/local/bin/nanoleaf-daemon << 'PYEOF'\n(.*?)\nPYEOF",
    SOURCE,
    re.DOTALL,
)
if PAYLOAD is None:
    raise RuntimeError("Could not locate the Nanoleaf daemon Python heredoc")

fake_pil = types.ModuleType("PIL")
fake_pil.__dict__["Image"] = object()
with patch.dict(
    sys.modules,
    {"hid": types.ModuleType("hid"), "mss": types.ModuleType("mss"), "PIL": fake_pil},
):
    DAEMON = types.ModuleType("nanoleaf_daemon_test")
    exec(compile(PAYLOAD.group(1), "nanoleaf-daemon", "exec"), DAEMON.__dict__)


def make_frame(height=100, width=200, top=15, bottom=15, content=100):
    frame = np.zeros((height, width, 3), dtype=np.uint8)
    frame[top : height - bottom, :, :] = content
    return frame


class LetterboxDetectionTests(unittest.TestCase):
    def make_sampler(self, enabled=True):
        config = copy.deepcopy(DAEMON.DEFAULT_CONFIG)
        config["detect_letterbox"] = enabled
        return DAEMON.X11ScreenSampler(config)

    def test_detects_paired_bars_only_when_center_has_visible_content(self):
        sampler = self.make_sampler()
        self.assertEqual(sampler.detect_letterbox_bars(make_frame()), (15, 15))
        self.assertIsNone(sampler.detect_letterbox_bars(make_frame(top=15, bottom=0)))
        self.assertIsNone(
            sampler.detect_letterbox_bars(np.zeros((100, 200, 3), dtype=np.uint8))
        )
        self.assertIsNone(sampler.detect_letterbox_bars(make_frame(content=20)))

    def test_detection_is_opt_in_and_default_is_disabled(self):
        self.assertFalse(DAEMON.DEFAULT_CONFIG["detect_letterbox"])
        sampler = self.make_sampler(enabled=False)
        self.assertIsNone(sampler.detect_letterbox_bars(make_frame()))

    def test_requires_eight_consistent_frames_and_releases_after_eight_misses(self):
        sampler = self.make_sampler()
        frame = make_frame()
        for _ in range(7):
            self.assertIsNone(sampler.update_letterbox_detection(frame))
        self.assertEqual(sampler.update_letterbox_detection(frame), (15, 15))

        full_frame = make_frame(top=0, bottom=0)
        for _ in range(7):
            self.assertEqual(sampler.update_letterbox_detection(full_frame), (15, 15))
        self.assertIsNone(sampler.update_letterbox_detection(full_frame))

    def test_gradually_drifting_bars_do_not_count_as_consistent(self):
        sampler = self.make_sampler()
        for size in (10, 12, 14, 16, 18, 20, 22, 24):
            frame = make_frame(top=size, bottom=size)
            self.assertIsNone(sampler.update_letterbox_detection(frame))

    def test_active_bars_do_not_follow_drift_without_stable_reconfirmation(self):
        sampler = self.make_sampler()
        original = make_frame()
        for _ in range(8):
            sampler.update_letterbox_detection(original)
        self.assertEqual(sampler.letterbox_active, (15, 15))

        for size in range(16, 25):
            frame = make_frame(top=size, bottom=size)
            self.assertEqual(sampler.update_letterbox_detection(frame), (15, 15))

        sampler.update_letterbox_detection(make_frame(top=0, bottom=0))
        stable_new_size = make_frame(top=24, bottom=24)
        for _ in range(7):
            self.assertEqual(
                sampler.update_letterbox_detection(stable_new_size), (15, 15)
            )
        self.assertEqual(sampler.update_letterbox_detection(stable_new_size), (24, 24))

    def test_filter_maps_bars_to_top_bottom_and_reversed_left_samples(self):
        sampler = self.make_sampler()
        colors = [(100, 100, 100)] * 4
        bars = (15, 15)

        self.assertEqual(
            sampler.filter_letterbox_samples(colors, "top", bars, 100), [(0, 0, 0)] * 4
        )
        self.assertEqual(
            sampler.filter_letterbox_samples(colors, "bottom", bars, 100),
            [(0, 0, 0)] * 4,
        )
        self.assertEqual(
            sampler.filter_letterbox_samples(colors, "right", (10, 20), 100),
            [(100, 100, 100), (100, 100, 100), (100, 100, 100), (0, 0, 0)],
        )
        self.assertEqual(
            sampler.filter_letterbox_samples(colors, "left", (10, 20), 100),
            [(0, 0, 0), (100, 100, 100), (100, 100, 100), (100, 100, 100)],
        )
        self.assertIs(
            sampler.filter_letterbox_samples(colors, "right", None, 100), colors
        )

    def test_capture_suppresses_only_leds_mapped_to_detected_bands(self):
        config = copy.deepcopy(DAEMON.DEFAULT_CONFIG)
        config.update(
            {
                "top": [0, 3],
                "right": [4, 7],
                "bottom": [8, 11],
                "left": [12, 15],
                "detect_letterbox": True,
                "color_smoothing": 1.0,
            }
        )
        sampler = DAEMON.X11ScreenSampler(config)
        sampler.capture_frame = lambda: make_frame()
        for _ in range(7):
            sampler.capture()
        output = sampler.capture()

        led_colors = [tuple(output[i : i + 3]) for i in range(0, len(output), 3)]
        self.assertEqual(led_colors[0:4], [(0, 0, 0)] * 4)
        self.assertEqual(led_colors[4], (0, 0, 0))
        self.assertNotEqual(led_colors[5], (0, 0, 0))
        self.assertNotEqual(led_colors[6], (0, 0, 0))
        self.assertEqual(led_colors[7], (0, 0, 0))
        self.assertEqual(led_colors[8:12], [(0, 0, 0)] * 4)
        self.assertEqual(led_colors[12], (0, 0, 0))
        self.assertNotEqual(led_colors[13], (0, 0, 0))
        self.assertNotEqual(led_colors[14], (0, 0, 0))
        self.assertEqual(led_colors[15], (0, 0, 0))


if __name__ == "__main__":
    unittest.main()
