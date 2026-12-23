from io import StringIO
import json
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
SESSION = (MODULES / "tv-session.sh").read_text()


def load_wallpaper():
    payload = re.search(
        r"cat > /usr/local/lib/tv_wallpaper.py << 'PYEOF'\n(.*?)\nPYEOF", SESSION, re.S,
    ).group(1)
    wallpaper = types.ModuleType("tv_wallpaper")
    exec(compile(payload, "tv_wallpaper.py", "exec"), wallpaper.__dict__)
    return wallpaper


class WallpaperTests(unittest.TestCase):
    def setUp(self):
        self.wallpaper = load_wallpaper()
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
            b"Color=#091323\r\nOverlay=false\r\n\r\n[Titles]\r\nEnabled=true\r\nColor=#ffffff\r\n"
            b"[Scroll Indicators]\r\nFillColor=#ffffff\r\n"
            b"[Clock]\r\nShowDate=true\r\nFontColor=#F5FAFF\r\n[Main]\r\nEntry1=Custom;icon;command\r\n"
        )
        self.config.chmod(0o640)
        self.assertEqual(self.wallpaper.accent(), self.wallpaper.accent("Midnight"))
        self.assertEqual(self.wallpaper.apply("Deep Teal"), "Deep Teal")
        self.assertEqual(self.wallpaper.current(self.config), "Deep Teal")
        self.assertEqual(self.wallpaper.accent(), self.wallpaper.accent("Deep Teal"))
        self.assertEqual(self.config.stat().st_mode & 0o777, 0o640)
        wallpaper = self.wallpaper.wallpaper_path("Deep Teal")
        self.assertEqual(self.wallpaper.background_path(), wallpaper)
        self.assertEqual(self.wallpaper.background_path("Deep Teal"), wallpaper)
        self.assertEqual(self.config.read_bytes(),
                         (f"[Background]\r\nMode=Image\r\nImage={wallpaper}\r\nColor=#102D33\r\n; keep this\r\n"
                          "Overlay=false\r\n\r\n[Titles]\r\nColor=#9befda\r\nEnabled=true\r\n"
                          "[Scroll Indicators]\r\nFillColor=#9befda\r\n"
                          "[Clock]\r\nShowDate=true\r\nFontColor=#F5FAFF\r\n"
                          "[Main]\r\nEntry1=Custom;icon;command\r\n").encode())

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

    def test_generate_distinct_widescreen_variants_with_readable_accents(self):
        try:
            from PIL import Image, ImageColor
        except ImportError:
            self.skipTest("Pillow unavailable")

        linear = [(n/255/12.92 if n <= 10 else ((n/255 + .055)/1.055)**2.4) for n in range(256)]

        def luminance(rgb):
            red, green, blue = (linear[value] for value in rgb)
            return .2126*red + .7152*green + .0722*blue

        self.wallpaper.install_wallpapers(self.config)
        swatches = set()
        for name in self.wallpaper.COLORS:
            with self.subTest(palette=name), Image.open(self.wallpaper.background_path(name)) as image:
                self.assertEqual(image.size, (1920, 1080))
                self.assertNotEqual(image.getpixel((1350, 380)), image.getpixel((0, 0)))
                swatches.add(image.getpixel((1350, 380)))
                color = self.wallpaper.accent(name)
                self.assertRegex(color, r"^#[0-9a-f]{6}$")
                sample = image.resize((480, 270))
                pixels = sample.get_flattened_data() if hasattr(sample, "get_flattened_data") else sample.getdata()
                brightest = max(map(luminance, pixels))
                for foreground in (color, "#CDDAEB", "#F5FAFF"):
                    self.assertGreaterEqual((luminance(ImageColor.getrgb(foreground)) + .05) / (brightest + .05), 4.5)
        self.assertEqual(len(swatches), len(self.wallpaper.COLORS))
        with Image.open(self.wallpaper.background_path("Orange Aurora")) as image:
            red, green, blue = image.getpixel((1350, 380))
            self.assertGreater(red, green)
            self.assertGreater(green, blue)


class HomeEntriesTests(unittest.TestCase):
    def generate_home(self, home, apps):
        generator = re.search(
            r'MAIN_APP_MENU=\$\(python3.*?PYEOF\'\n(.*?)\nPYEOF', FLEX, re.S,
        ).group(1)
        with (
            patch.dict(sys.modules, {"tv_wallpaper": load_wallpaper()}),
            patch.object(sys, "argv", ["-", str(home), *apps]),
            patch("sys.stdout", new_callable=StringIO) as stdout,
        ):
            exec(compile(generator, "flex-home", "exec"), {})
        return stdout.getvalue().splitlines()

    def test_regeneration_keeps_available_apps_and_only_shows_visible_ones(self):
        apps = [
            "Entry1=Jellyfin;/icons/jellyfin.png;/usr/local/bin/launch-fladder",
            "Entry2=Photos;/icons/photos.png;/usr/local/bin/launch-photos",
        ]
        with tempfile.TemporaryDirectory() as directory:
            home = Path(directory)
            flex = home / ".config/flex-launcher"
            flex.mkdir(parents=True)
            (flex / "config.ini").write_text(
                "[Main]\nEntry1=Custom;/icons/custom.png;/opt/custom\n"
                "Entry2=VLC;/icons/vlc.png;/usr/local/bin/launch-vlc\n"
                "Entry3=Settings;/icons/settings.png;/usr/local/bin/tv-av-settings\n"
                "Entry4=Options;/icons/options.png;:submenu Options\n"
            )
            manifest = flex / "available-apps.json"
            manifest.write_text(json.dumps(["Entry7=Old hidden app;/icons/old.png;/opt/old"]))
            hidden = home / ".config/dietpi-tv/hidden-apps.json"
            hidden.parent.mkdir()
            hidden.write_text(json.dumps(["/usr/local/bin/launch-fladder", "/opt/old"]))
            visible = self.generate_home(home, apps)
            self.assertEqual(
                json.loads(manifest.read_text()),
                [*apps, "Entry3=Custom;/icons/custom.png;/opt/custom", "Entry4=Old hidden app;/icons/old.png;/opt/old"],
            )
            self.assertEqual(
                visible,
                [apps[1].replace("Entry2=", "Entry1="),
                 "Entry2=Custom;/icons/custom.png;/opt/custom",
                 f"Entry3=Options;{flex}/assets/icons/options.png;:submenu Options"],
            )

    def test_regeneration_retains_store_visibility_if_hidden_preferences_are_invalid(self):
        from test_app_store import APP_STORE

        with tempfile.TemporaryDirectory() as directory:
            home = Path(directory)
            flex = home / ".config/flex-launcher"
            flex.mkdir(parents=True)
            config = flex / "config.ini"
            manifest = flex / "available-apps.json"
            hidden = home / ".config/dietpi-tv/hidden-apps.json"
            photos = APP_STORE.APP_COMMANDS["photos"]
            options = f"Options;{flex}/assets/icons/options.png;:submenu Options"
            tile = f"Entry1=Photos;/icons/photos.png;{photos}"
            config.write_text("[Main]\n" + "\n".join(self.generate_home(home, [tile])) + "\n")
            self.assertIn(tile, config.read_text())
            with patch.object(APP_STORE, "youtube_launcher_available", return_value=False):
                APP_STORE.replace_main_entries(config, {"photos": True}, (photos, True))
                for bad_state in ("[", "{}", json.dumps([None]), json.dumps([":submenu Options"])):
                    with self.subTest(state=bad_state):
                        hidden.write_text(bad_state)
                        self.assertEqual(self.generate_home(home, [tile]), [f"Entry1={options}"])
                        self.assertEqual(hidden.read_text(), bad_state)
                        self.assertEqual(json.loads(manifest.read_text()), [tile])
                        with self.assertRaises(ValueError):
                            APP_STORE.replace_main_entries(config, {"photos": True})
                hidden.write_text(json.dumps([photos]))
                APP_STORE.replace_main_entries(config, {"photos": True}, (photos, False))
            self.assertIn(tile, config.read_text())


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
            for name in set(re.findall(r"\$\{ICON_DIR\}/([a-z]+)\.png", FLEX)) | {"options"}:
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
