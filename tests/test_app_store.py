import re
import subprocess
import tempfile
import types
import unittest
from pathlib import Path
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[1]
SOURCE = (ROOT / "modules" / "app-store.sh").read_text()


def payload(path):
    match = re.search(
        rf"cat > {re.escape(path)} << 'PYEOF'\n(.*?)\nPYEOF",
        SOURCE,
        re.DOTALL,
    )
    if match is None:
        raise RuntimeError(f"Could not locate generated Python payload: {path}")
    compile(match.group(1), path, "exec")
    return match.group(1)


ADMIN_SOURCE = payload("/usr/local/sbin/tv-app-store-admin")
UI_SOURCE = payload("/usr/local/bin/tv-app-store")
ADMIN = types.ModuleType("app_store_admin_test")
exec(compile(ADMIN_SOURCE, "tv-app-store-admin", "exec"), ADMIN.__dict__)

fake_tk = types.ModuleType("tkinter")
fake_tk.Tk = type("Tk", (), {})
fake_ui = types.ModuleType("tv_ui")
for name in (
    "AMBER",
    "BG_CANVAS",
    "BG_CARD",
    "BG_ELEVATED",
    "BG_FOCUS",
    "BORDER_SUB",
    "CORAL",
    "IVORY",
    "MINT",
    "STONE",
):
    setattr(fake_ui, name, name)
fake_ui.PillBadge = object
fake_ui.RoundedCard = object
with patch.dict("sys.modules", {"tkinter": fake_tk, "tv_ui": fake_ui}):
    APP_STORE = types.ModuleType("app_store_ui_test")
    exec(compile(UI_SOURCE, "tv-app-store", "exec"), APP_STORE.__dict__)


class AppStoreTests(unittest.TestCase):
    def test_generated_scripts_compile(self):
        compile(ADMIN_SOURCE, "tv-app-store-admin", "exec")
        compile(UI_SOURCE, "tv-app-store", "exec")

    def test_remote_ok_uses_control_level_bindings_for_single_activation(self):
        self.assertNotIn('self.bind("<Return>"', UI_SOURCE)
        self.assertNotIn('self.bind("<KP_Enter>"', UI_SOURCE)
        self.assertIn('widget.bind("<Return>"', UI_SOURCE)
        self.assertIn('widget.bind("<KP_Enter>"', UI_SOURCE)
        self.assertIn("self.pending_install is not None", UI_SOURCE)

    def test_install_command_uses_only_fixed_catalog_ids(self):
        self.assertEqual(
            APP_STORE.build_install_command(["fladder", "youtube"]),
            [
                "/usr/bin/sudo",
                "-A",
                "--",
                "/usr/local/sbin/tv-app-store-admin",
                "--install",
                "fladder",
                "youtube",
            ],
        )
        self.assertEqual(
            APP_STORE.build_install_command(["bluetooth"])[-1], "bluetooth"
        )
        for requested in ([], ["unknown"], ["fladder", "fladder"]):
            with self.subTest(requested=requested), self.assertRaises(ValueError):
                APP_STORE.build_install_command(requested)

    def test_admin_rejects_unknown_app_without_running_package_commands(self):
        with (
            patch.object(ADMIN.os, "geteuid", return_value=0),
            patch.object(ADMIN.subprocess, "run") as run,
        ):
            self.assertEqual(ADMIN.main(["--install", "unknown"]), 2)
        run.assert_not_called()

    def test_youtube_catalog_status_requires_chromium_not_vacuumtube(self):
        with (
            patch.object(
                ADMIN.shutil,
                "which",
                side_effect=lambda name: (
                    "/usr/bin/vacuumtube" if name == "vacuumtube" else None
                ),
            ),
            patch.object(ADMIN.os.path, "isfile", return_value=False),
        ):
            self.assertFalse(ADMIN.is_installed("youtube"))
        with patch.object(
            ADMIN.shutil,
            "which",
            side_effect=lambda name: (
                "/usr/bin/chromium-browser" if name == "chromium-browser" else None
            ),
        ):
            self.assertTrue(ADMIN.is_installed("youtube"))

    def test_bluetooth_receiver_installs_fixed_pipewire_bluez_stack(self):
        commands = []
        with (
            patch.object(
                ADMIN,
                "run",
                side_effect=lambda command: commands.append(command) or True,
            ),
            patch.object(ADMIN, "is_installed", return_value=True),
        ):
            self.assertTrue(ADMIN.install_app("bluetooth"))
        self.assertEqual(
            commands,
            [
                ["/usr/bin/apt-get", "update"],
                [
                    "/usr/bin/apt-get",
                    "install",
                    "-y",
                    "--no-install-recommends",
                    "bluez",
                    "libspa-0.2-bluetooth",
                    "blueman",
                ],
                ["/usr/bin/systemctl", "enable", "--now", "bluetooth.service"],
            ],
        )

    def test_bluetooth_receiver_status_requires_packages_and_active_service(self):
        with patch.object(
            ADMIN.subprocess,
            "run",
            side_effect=[
                types.SimpleNamespace(returncode=0, stdout="installed")
                for _ in range(3)
            ]
            + [types.SimpleNamespace(returncode=0) for _ in range(2)],
        ) as run:
            self.assertTrue(ADMIN.is_installed("bluetooth"))
        self.assertEqual(
            [call.args[0][-1] for call in run.call_args_list],
            [
                "bluez",
                "libspa-0.2-bluetooth",
                "blueman",
                "bluetooth.service",
                "bluetooth.service",
            ],
        )

    def test_bluetooth_receiver_is_not_installed_when_service_is_disabled(self):
        with patch.object(
            ADMIN.subprocess,
            "run",
            side_effect=[
                types.SimpleNamespace(returncode=0, stdout="installed")
                for _ in range(3)
            ]
            + [types.SimpleNamespace(returncode=1)],
        ):
            self.assertFalse(ADMIN.is_installed("bluetooth"))

    def test_bluetooth_launcher_shell_payload_is_valid(self):
        match = re.search(
            r"cat > /usr/local/bin/launch-bluetooth-audio << 'EOF'\n(.*?)\nEOF",
            (ROOT / "modules" / "launchers.sh").read_text(),
            re.DOTALL,
        )
        self.assertIsNotNone(match)
        result = subprocess.run(
            ["bash", "-n"], input=match.group(1), text=True, capture_output=True
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("blueman-applet", match.group(1))
        self.assertIn("blueman-manager", match.group(1))

    def test_limusic_installs_snapd_and_fixed_strict_snap_package(self):
        commands = []
        with (
            patch.object(ADMIN.os.path, "isfile", return_value=True),
            patch.object(
                ADMIN,
                "run",
                side_effect=lambda command: commands.append(command) or True,
            ),
            patch.object(
                ADMIN.subprocess,
                "run",
                return_value=types.SimpleNamespace(returncode=0, stdout="strict\n"),
            ) as run,
            patch.object(ADMIN, "is_installed", return_value=True),
        ):
            self.assertTrue(ADMIN.install_app("limusic"))
        self.assertEqual(
            commands,
            [
                ["/usr/bin/systemctl", "enable", "--now", "snapd.socket"],
                ["/usr/bin/snap", "install", "limusic"],
            ],
        )
        run.assert_called_once_with(
            ["/usr/bin/snap", "debug", "confinement"],
            capture_output=True,
            text=True,
            check=False,
            timeout=30,
        )

    def test_limusic_refuses_to_install_when_strict_confinement_is_unavailable(self):
        commands = []
        with (
            patch.object(ADMIN.os.path, "isfile", return_value=True),
            patch.object(
                ADMIN,
                "run",
                side_effect=lambda command: commands.append(command) or True,
            ),
            patch.object(
                ADMIN.subprocess,
                "run",
                return_value=types.SimpleNamespace(returncode=0, stdout="partial\n"),
            ),
            patch.object(ADMIN, "is_installed") as installed,
        ):
            self.assertFalse(ADMIN.install_app("limusic"))
        self.assertEqual(
            commands, [["/usr/bin/systemctl", "enable", "--now", "snapd.socket"]]
        )
        installed.assert_not_called()

    def test_limusic_snap_status_uses_fixed_package_name(self):
        with (
            patch.object(ADMIN.os.path, "isfile", return_value=True),
            patch.object(
                ADMIN.subprocess,
                "run",
                return_value=types.SimpleNamespace(returncode=0),
            ) as run,
        ):
            self.assertTrue(ADMIN.is_installed("limusic"))
        run.assert_called_once_with(
            ["/usr/bin/snap", "list", "limusic"],
            stdout=ADMIN.subprocess.DEVNULL,
            stderr=ADMIN.subprocess.DEVNULL,
            check=False,
            timeout=15,
        )

    def test_youtube_installs_only_the_fixed_chromium_package(self):
        with (
            patch.object(
                ADMIN.subprocess,
                "run",
                side_effect=[
                    types.SimpleNamespace(returncode=0),
                    types.SimpleNamespace(returncode=0),
                ],
            ) as run,
            patch.object(ADMIN.shutil, "which", return_value="/usr/bin/chromium"),
        ):
            self.assertTrue(ADMIN.install_app("youtube"))
        self.assertEqual(
            [call.args[0] for call in run.call_args_list],
            [
                ["/usr/bin/apt-get", "update"],
                [
                    "/usr/bin/apt-get",
                    "install",
                    "-y",
                    "--no-install-recommends",
                    "chromium",
                ],
            ],
        )
        self.assertTrue(
            all(
                call.kwargs["env"]["DEBIAN_FRONTEND"] == "noninteractive"
                for call in run.call_args_list
            )
        )

    def test_youtube_launcher_shell_payload_is_valid_and_supports_both_names(self):
        match = re.search(
            r"cat > /usr/local/bin/launch-youtube << 'EOF'\n(.*?)\nEOF",
            (ROOT / "modules" / "launchers.sh").read_text(),
            re.DOTALL,
        )
        self.assertIsNotNone(match)
        result = subprocess.run(
            ["bash", "-n"], input=match.group(1), text=True, capture_output=True
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("command -v chromium-browser", match.group(1))

    def test_limusic_launcher_shell_payload_is_valid(self):
        match = re.search(
            r"cat > /usr/local/bin/launch-limusic << 'EOF'\n(.*?)\nEOF",
            (ROOT / "modules" / "launchers.sh").read_text(),
            re.DOTALL,
        )
        self.assertIsNotNone(match)
        result = subprocess.run(
            ["bash", "-n"], input=match.group(1), text=True, capture_output=True
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("snap run limusic", match.group(1))
        self.assertIn('APP_STATE_VALUE="limusic|$$"', match.group(1))
        self.assertIn(
            'printf \'%s\\n\' "$APP_STATE_VALUE" > "$APP_STATE"', match.group(1)
        )

    def test_launcher_refresh_keeps_options_and_existing_custom_entries(self):
        with tempfile.TemporaryDirectory() as directory:
            config = Path(directory) / "config.ini"
            config.write_text(
                "[Main]\n"
                "Entry1=Old Jellyfin;/tmp/old.png;/usr/local/bin/launch-fladder\n"
                "Entry2=Custom;/tmp/custom.png;/usr/local/bin/launch-custom\n"
                "Entry3=Options;/tmp/options.png;:submenu Options\n"
                "\n[Options]\nEntry1=Apps;/tmp/apps.png;/usr/local/bin/tv-app-store\n",
                encoding="utf-8",
            )
            APP_STORE.replace_main_entries(config, {"fladder": False, "youtube": True})
            result = config.read_text(encoding="utf-8")

        self.assertIn("Entry1=YouTube;", result)
        self.assertIn(
            "Entry2=Custom;/tmp/custom.png;/usr/local/bin/launch-custom", result
        )
        self.assertIn("Entry3=Options;", result)
        self.assertIn(
            "[Options]\nEntry1=Apps;/tmp/apps.png;/usr/local/bin/tv-app-store", result
        )
        self.assertNotIn("Old Jellyfin", result)

    def test_launcher_refresh_keeps_youtube_tile_for_vacuumtube_only(self):
        with tempfile.TemporaryDirectory() as directory:
            config = Path(directory) / "config.ini"
            config.write_text(
                "[Main]\nEntry1=YouTube;x;/usr/local/bin/launch-youtube\n"
                "Entry2=Options;x;:submenu Options\n[Options]\n",
                encoding="utf-8",
            )
            with patch.object(
                APP_STORE.shutil,
                "which",
                side_effect=lambda name: (
                    "/usr/bin/vacuumtube" if name == "vacuumtube" else None
                ),
            ):
                APP_STORE.replace_main_entries(
                    config, {"fladder": False, "youtube": False, "limusic": False}
                )
            result = config.read_text(encoding="utf-8")
        self.assertIn("Entry1=YouTube;", result)
        self.assertIn("/usr/local/bin/launch-youtube", result)
        self.assertNotIn("Entry2=YouTube;", result)

    def test_launcher_refresh_adds_limusic_desktop_tile(self):
        with tempfile.TemporaryDirectory() as directory:
            config = Path(directory) / "config.ini"
            config.write_text(
                "[Main]\nEntry1=Options;x;:submenu Options\n[Options]\n",
                encoding="utf-8",
            )
            APP_STORE.replace_main_entries(
                config, {"fladder": False, "youtube": False, "limusic": True}
            )
            result = config.read_text(encoding="utf-8")
        self.assertIn("Entry1=LiMusic;", result)
        self.assertIn("/usr/local/bin/launch-limusic", result)
        self.assertIn("Entry2=Options;", result)

    def test_launcher_refresh_adds_bluetooth_audio_tile(self):
        with tempfile.TemporaryDirectory() as directory:
            config = Path(directory) / "config.ini"
            config.write_text(
                "[Main]\nEntry1=Options;x;:submenu Options\n[Options]\n",
                encoding="utf-8",
            )
            APP_STORE.replace_main_entries(
                config,
                {
                    "fladder": False,
                    "youtube": False,
                    "limusic": False,
                    "bluetooth": True,
                },
            )
            result = config.read_text(encoding="utf-8")
        self.assertIn("Entry1=Bluetooth Audio;", result)
        self.assertIn("/usr/local/bin/launch-bluetooth-audio", result)
        self.assertIn("Entry2=Options;", result)

    def test_launcher_refresh_rejects_a_symlinked_config(self):
        with tempfile.TemporaryDirectory() as directory:
            target = Path(directory) / "target.ini"
            target.write_text(
                "[Main]\nEntry1=Options;x;:submenu Options\n[Options]\n",
                encoding="utf-8",
            )
            link = Path(directory) / "config.ini"
            link.symlink_to(target)
            with self.assertRaises(RuntimeError):
                APP_STORE.replace_main_entries(link, {"fladder": True, "youtube": True})
            self.assertIn("Entry1=Options", target.read_text(encoding="utf-8"))


if __name__ == "__main__":
    unittest.main()
