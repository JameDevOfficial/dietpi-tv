import re
import unittest
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]
SOURCE = (ROOT / "modules" / "launchers.sh").read_text()


class PhotosLauncherTests(unittest.TestCase):
    def test_launcher_is_appended_and_uses_feH(self):
        marker = "cat > /usr/local/bin/launch-photos << 'EOF'\n"
        self.assertIn(marker, SOURCE)
        payload = SOURCE.rsplit(marker, 1)[1].split("\nEOF", 1)[0]
        self.assertTrue(payload.startswith("#!/usr/bin/env bash"))
        self.assertIn('default_folder="$HOME/Pictures"', payload)
        self.assertIn("find \"$mount_root\"", payload)
        self.assertIn("yad --list", payload)
        self.assertIn("zenity --list", payload)
        self.assertIn("No photos found", payload)
        self.assertIn("exec feh --fullscreen", payload)
        self.assertIn("--recursive", payload)
        self.assertIn("--start-at", payload)

    def test_does_not_mount_drives_and_installs_executable(self):
        payload = SOURCE.rsplit("cat > /usr/local/bin/launch-photos << 'EOF'\n", 1)[1]
        payload = payload.split("\nEOF", 1)[0]
        self.assertNotRegex(payload, re.compile(r"\bmount\b", re.IGNORECASE))
        self.assertIn("chmod +x /usr/local/bin/launch-photos", SOURCE)


if __name__ == "__main__":
    unittest.main()
