import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
import types
import unittest
from unittest.mock import patch


MODULES = Path(__file__).resolve().parents[1] / "modules"
FLEX = (MODULES / "flex-config.sh").read_text()


class WallpaperTests(unittest.TestCase):
    def setUp(self):
        source = (MODULES / "tv-session.sh").read_text()
        payload = re.search(
            r"cat > /usr/local/lib/tv_wallpaper.py << 'PYEOF'\n(.*?)\nPYEOF", source, re.S,
        ).group(1)
        self.wallpaper = types.ModuleType("tv_wallpaper")
        exec(compile(payload, "tv_wallpaper.py", "exec"), self.wallpaper.__dict__)
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.config = Path(directory.name) / "config.ini"
        self.enterContext(patch.object(self.wallpaper, "config_path", return_value=self.config))
        for name in self.wallpaper.COLORS:
            path = self.wallpaper.wallpaper_path(name)
            path.parent.mkdir(parents=True, exist_ok=True)
            path.touch()

    def test_apply_preserves_other_settings_and_can_be_read_during_installation(self):
        self.config.write_bytes(
            b"[Background]\r\n; keep this\r\nMode=Image\r\nImage=/old.jpg\r\n"
            b"Color=#091323\r\nOverlay=false\r\n\r\n[Main]\r\nEntry1=Custom;icon;command\r\n"
        )
        self.config.chmod(0o640)
        self.assertEqual(self.wallpaper.current(), "Midnight")
        self.assertEqual(self.wallpaper.apply("Deep Teal"), "Deep Teal")
        self.assertEqual(self.wallpaper.current(self.config), "Deep Teal")
        self.assertEqual(self.config.stat().st_mode & 0o777, 0o640)
        wallpaper = self.wallpaper.wallpaper_path("Deep Teal")
        self.assertEqual(self.config.read_bytes(),
                         (f"[Background]\r\nMode=Image\r\nImage={wallpaper}\r\nColor=#102D33\r\n; keep this\r\n"
                          "Overlay=false\r\n\r\n[Main]\r\nEntry1=Custom;icon;command\r\n").encode())

    def test_missing_background_section_and_unknown_color(self):
        self.config.write_text("[Main]\nEntry1=Custom;icon;command")
        with self.assertRaises(ValueError):
            self.wallpaper.apply("no such color")
        self.assertEqual(self.wallpaper.current(), "Midnight")
        self.wallpaper.apply("Slate")
        self.assertEqual(self.wallpaper.current(), "Slate")
        self.assertIn("Entry1=Custom;icon;command\n\n[Background]\n", self.config.read_text())

    def test_symlink_rejected_without_overwriting_target(self):
        target = self.config.with_name("custom.ini")
        target.write_text("[Background]\nMode=Color\nColor=#102D33\n")
        self.config.symlink_to(target)
        self.assertEqual(self.wallpaper.current(), "Midnight")
        with self.assertRaises(OSError):
            self.wallpaper.apply("Slate")
        self.assertTrue(self.config.is_symlink())
        self.assertIn("#102D33", target.read_text())

    def test_existing_solid_choice_migrates_to_corresponding_aurora(self):
        self.config.write_text("[Background]\nMode=Color\nColor=#25213c\n")
        self.assertEqual(self.wallpaper.current(), "Ink Violet")
        self.wallpaper.apply(self.wallpaper.current())
        self.assertIn("ink-violet.jpg", self.config.read_text())
        self.assertEqual(self.wallpaper.current(), "Ink Violet")

    def test_generate_seven_distinct_widescreen_variants(self):
        try:
            from PIL import Image
        except ImportError:
            self.skipTest("Pillow unavailable")
        self.wallpaper.install_wallpapers(self.config)
        swatches = set()
        for name in self.wallpaper.COLORS:
            with Image.open(self.wallpaper.wallpaper_path(name)) as image:
                self.assertEqual(image.size, (1920, 1080))
                self.assertNotEqual(image.getpixel((1350, 380)), image.getpixel((0, 0)))
                swatches.add(image.getpixel((1350, 380)))
        self.assertEqual(len(swatches), 7)


class ArtworkTests(unittest.TestCase):
    def test_every_focus_icon_keeps_the_same_artwork(self):
        try:
            from PIL import Image, ImageChops
        except ImportError:
            self.skipTest("Pillow unavailable")
        if not shutil.which("rsvg-convert"):
            self.skipTest("librsvg2-bin unavailable")
        generator = re.search(r'python3 - "\$ICON_DIR" << \'PYEOF\'\n(.*?)\nPYEOF', FLEX, re.S).group(1)
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            output = root / "assets/icons"
            output.mkdir(parents=True)
            curl = root / "curl"
            curl.write_text("""#!/bin/sh
printf '%s' '<svg xmlns="http://www.w3.org/2000/svg" width="24" height="24"><circle cx="12" cy="12" r="8"/></svg>'
""")
            curl.chmod(0o755)
            environment = {**os.environ, "PATH": f"{root}:{os.environ['PATH']}"}
            old_artwork = output / "old-focus.txt"
            old_artwork.write_text("Old generated artwork")
            (output / "jellyfin_selected.png").symlink_to(old_artwork)
            subprocess.run([sys.executable, "-", output], input=generator, text=True, check=True,
                           timeout=15, env=environment)
            self.assertTrue((output.parent / "artwork-source/ATTRIBUTION.txt").is_file())
            self.assertEqual(old_artwork.read_text(), "Old generated artwork")
            self.assertFalse((output / "jellyfin_selected.png").is_symlink())
            for name in set(re.findall(r"\$\{ICON_DIR\}/([a-z]+)\.png", FLEX)):
                with self.subTest(icon=name):
                    with Image.open(output / f"{name}.png") as regular:
                        with Image.open(output / f"{name}_selected.png") as focused:
                            center = (48, 48, 208, 208)
                            self.assertEqual(regular.crop(center).tobytes(), focused.crop(center).tobytes())
                            delta = ImageChops.difference(regular, focused).getbbox()
                            self.assertIsNotNone(delta, "focused artwork has no outline")
                            self.assertEqual(regular.getpixel((128, 5))[3], 0)
                            self.assertEqual(focused.getpixel((128, 5)), (245, 250, 255, 255))


if __name__ == "__main__":
    unittest.main()
