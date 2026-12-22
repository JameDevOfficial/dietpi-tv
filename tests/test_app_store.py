import json
import queue
import re
import subprocess
import tempfile
import types
import unittest
from pathlib import Path
from unittest.mock import MagicMock, Mock, call, patch

ROOT = Path(__file__).resolve().parents[1]


def payload(module, path, delimiter="PYEOF"):
    source = (ROOT / "modules" / module).read_text()
    match = re.search(
        rf"cat > {re.escape(path)} << '{delimiter}'\n(.*?)\n{delimiter}",
        source,
        re.DOTALL,
    )
    if match is None:
        raise RuntimeError(f"Could not locate generated payload: {path}")
    return match.group(1)


def load_script(path):
    module = types.ModuleType(Path(path).name)
    exec(compile(payload("app-store.sh", path), path, "exec"), module.__dict__)
    return module


ADMIN = load_script("/usr/local/sbin/tv-app-store-admin")
fake_tk = types.ModuleType("tkinter")
fake_tk.Tk = type("Tk", (), {})
fake_surface = types.ModuleType("tv_surface")
fake_surface.Deck = Mock()
with patch.dict("sys.modules", {"tkinter": fake_tk, "tv_surface": fake_surface}):
    APP_STORE = load_script("/usr/local/bin/tv-app-store")


class AppStoreTests(unittest.TestCase):
    def test_install_allowlist_matches_between_ui_and_admin(self):
        self.assertEqual(tuple(APP_STORE.APPS), ADMIN.APP_IDS)
        self.assertEqual(
            APP_STORE.build_install_command(["fladder", "youtube", "vlc"]),
            ["/usr/bin/sudo", "-A", "--", "/usr/local/sbin/tv-app-store-admin",
             "--install", "fladder", "youtube", "vlc"],
        )
        for requested in ([], ["unknown"], ["fladder", "fladder"], ["--status"]):
            with self.subTest(requested=requested), self.assertRaises(ValueError):
                APP_STORE.build_install_command(requested)

    def test_admin_rejects_unknown_or_duplicate_app_before_running_any_commands(self):
        with (
            patch.object(ADMIN.os, "geteuid", return_value=0),
            patch.object(ADMIN.subprocess, "run") as run,
        ):
            for requested in (["unknown"], ["vlc", "vlc"]):
                self.assertEqual(ADMIN.main(["--install", *requested]), 2)
        run.assert_not_called()

    def test_catalog_status_uses_helper_directly_as_tv_user(self):
        status = {app: app == "limusic" for app in ADMIN.APP_IDS}
        with (
            patch.object(APP_STORE.os, "geteuid", return_value=1000),
            patch.object(APP_STORE, "is_root_managed_file", return_value=True),
            patch.object(APP_STORE.subprocess, "run", return_value=types.SimpleNamespace(
                returncode=0, stdout=json.dumps(status),
            )) as run,
        ):
            self.assertEqual(APP_STORE.read_installed_apps(), status)
        self.assertEqual(run.call_args.args[0], [APP_STORE.ADMIN_PATH, "--status"])

    def test_fladder_installs_the_same_system_flatpak(self):
        with (
            patch.object(ADMIN, "run", return_value=True) as run,
            patch.object(ADMIN, "is_installed", return_value=True),
        ):
            self.assertTrue(ADMIN.install_app("fladder"))
        self.assertEqual(run.call_args_list, [
            call(["/usr/bin/flatpak", "remote-add", "--system", "--if-not-exists",
                  "flathub", "https://flathub.org/repo/flathub.flatpakrepo"]),
            call(["/usr/bin/flatpak", "install", "--system", "--assumeyes",
                  "flathub", "nl.jknaapen.fladder"]),
        ])

    def test_youtube_catalog_status_checks_chromium_variants_only(self):
        for available, expected in (("vacuumtube", False), ("chromium", True), ("chromium-browser", True)):
            with self.subTest(available=available), patch.object(
                ADMIN.shutil, "which", side_effect=lambda name: name if name == available else None,
            ):
                self.assertEqual(ADMIN.is_installed("youtube"), expected)

    def test_youtube_and_vlc_install_fixed_debian_packages(self):
        for app_id, package in (("youtube", "chromium"), ("vlc", "vlc")):
            with (
                self.subTest(app_id=app_id),
                patch.object(ADMIN.subprocess, "run", return_value=types.SimpleNamespace(returncode=0)) as run,
                patch.object(ADMIN, "is_installed", return_value=True),
            ):
                self.assertTrue(ADMIN.install_app(app_id))
                self.assertEqual([item.args[0] for item in run.call_args_list], [
                    ["/usr/bin/apt-get", "update"],
                    ["/usr/bin/apt-get", "install", "-y", "--no-install-recommends", package],
                ])
                for item in run.call_args_list:
                    self.assertEqual(item.kwargs["env"]["DEBIAN_FRONTEND"], "noninteractive")

    def test_vlc_status_requires_the_fixed_executable(self):
        with (
            patch.object(ADMIN.os.path, "isfile", return_value=True) as is_file,
            patch.object(ADMIN.os, "access", side_effect=(False, True)) as access,
        ):
            self.assertFalse(ADMIN.is_installed("vlc"))
            self.assertTrue(ADMIN.is_installed("vlc"))
        is_file.assert_called_with("/usr/bin/vlc")
        access.assert_called_with("/usr/bin/vlc", ADMIN.os.X_OK)

    def test_bluetooth_installs_fixed_bluez_and_bluealsa_stack(self):
        with (
            patch.object(ADMIN, "run", return_value=True) as run,
            patch.object(ADMIN, "is_installed", return_value=True),
        ):
            self.assertTrue(ADMIN.install_app("bluetooth"))
        self.assertEqual(run.call_args_list, [
            call(["/usr/bin/apt-get", "update"]),
            call(["/usr/bin/apt-get", "install", "-y", "--no-install-recommends",
                  "bluez", "bluez-alsa-utils", "libasound2-plugins", "python3-dbus", "python3-gi"]),
            call(["/usr/bin/systemctl", "disable", "--now", "bluealsa-aplay.service"]),
            call(["/usr/bin/systemctl", "enable", "--now", "bluetooth.service", "bluealsa.service"]),
        ])

    def test_bluetooth_status_requires_services_and_session_owned_playback(self):
        commands = []
        statuses = {
            ("is-enabled", "bluetooth.service"): (0, "enabled"),
            ("is-active", "bluetooth.service"): (0, "active"),
            ("is-enabled", "bluealsa.service"): (0, "enabled"),
            ("is-active", "bluealsa.service"): (0, "active"),
            ("is-enabled", "bluealsa-aplay.service"): (1, "disabled"),
            ("is-active", "bluealsa-aplay.service"): (3, "inactive"),
        }

        def run(command, **_kwargs):
            commands.append(command)
            if command[0] == "/usr/bin/dpkg-query":
                return types.SimpleNamespace(returncode=0, stdout="installed")
            returncode, stdout = statuses[tuple(command[1:])]
            return types.SimpleNamespace(returncode=returncode, stdout=stdout)

        with patch.object(ADMIN.subprocess, "run", side_effect=run):
            self.assertTrue(ADMIN.is_installed("bluetooth"))
            self.assertEqual([command[1:] for command in commands[5:]], [list(key) for key in statuses])
            for key, wrong in (
                (("is-enabled", "bluetooth.service"), (1, "disabled")),
                (("is-active", "bluealsa.service"), (3, "inactive")),
                (("is-enabled", "bluealsa-aplay.service"), (0, "enabled")),
                (("is-active", "bluealsa-aplay.service"), (0, "active")),
            ):
                with self.subTest(service=key), patch.dict(statuses, {key: wrong}):
                    self.assertFalse(ADMIN.is_installed("bluetooth"))

    def test_limusic_privileged_install_only_installs_build_dependencies(self):
        with (
            patch.object(ADMIN.os, "geteuid", return_value=0),
            patch.object(ADMIN, "run", return_value=True) as run,
            patch.object(ADMIN, "is_installed") as installed,
        ):
            self.assertEqual(ADMIN.main(["--install", "limusic"]), 0)
        installed.assert_not_called()
        self.assertEqual(run.call_args_list, [
            call(["/usr/bin/apt-get", "update"]),
            call(["/usr/bin/apt-get", "install", "-y", "--no-install-recommends",
                  "git", "build-essential", "cmake", "pkg-config", "libwebkit2gtk-4.1-dev",
                  "libgtk-3-dev", "libssl-dev", "libdbus-1-dev", "libmpv-dev",
                  "libxkbcommon-dev", "libxkbcommon-x11-dev", "libwayland-dev",
                  "libfontconfig-dev", "libfreetype-dev"]),
        ])

    def test_limusic_status_requires_both_tv_user_executables(self):
        with tempfile.TemporaryDirectory() as directory:
            home = Path(directory)
            binaries = home / ".local/lib/tv-limusic"
            binaries.mkdir(parents=True)
            with patch.object(ADMIN.Path, "home", return_value=home):
                for name in ("limusic-native", "limusic-login"):
                    self.assertFalse(ADMIN.is_installed("limusic"))
                    binary = binaries / name
                    binary.touch()
                    self.assertFalse(ADMIN.is_installed("limusic"))
                    binary.chmod(0o755)
                self.assertTrue(ADMIN.is_installed("limusic"))

    def test_limusic_build_runs_directly_after_successful_sudo_and_streams_progress(self):
        order = []

        def launch(command, **kwargs):
            order.append(command)
            process = MagicMock()
            process.__enter__.return_value = process
            process.stdout = iter(["\x1b[32mWorking\x1b[0m\n"])
            process.wait.side_effect = lambda: order.append("wait") or 0
            if command[0] == APP_STORE.SUDO_PATH:
                self.assertEqual(kwargs["env"]["SUDO_ASKPASS"], APP_STORE.ASKPASS_PATH)
            return process

        progress = Mock()
        with (
            patch.object(APP_STORE, "current_session_username", return_value="tv"),
            patch.object(APP_STORE, "is_root_managed_file", return_value=True),
            patch.object(APP_STORE.subprocess, "Popen", side_effect=launch),
        ):
            APP_STORE.InstallTask(["limusic"], progress).run()
        self.assertEqual(order, [
            APP_STORE.build_install_command(["limusic"]), "wait", [APP_STORE.LIMUSIC_BUILD_PATH], "wait",
        ])
        self.assertEqual(progress.call_args_list, [
            call("System installation", ""), call("System installation", "Working"),
            call("Building LiMusic", ""), call("Building LiMusic", "Working"),
        ])

    def test_failed_or_untrusted_sudo_never_starts_limusic_build(self):
        process = MagicMock()
        process.__enter__.return_value = process
        process.stdout = iter(["denied\n"])
        process.wait.return_value = 1
        with (
            patch.object(APP_STORE, "current_session_username", return_value="tv"),
            patch.object(APP_STORE, "is_root_managed_file", side_effect=[True] * 4 + [False]),
            patch.object(APP_STORE.subprocess, "Popen", return_value=process) as popen,
        ):
            task = APP_STORE.InstallTask(["limusic"], Mock())
            with self.assertRaisesRegex(RuntimeError, r"System installation failed \(exit 1\).*\ndenied"):
                task.run()
            with self.assertRaisesRegex(RuntimeError, "root-managed"):
                task.run()
        popen.assert_called_once()

    def test_root_cannot_launch_a_build_or_read_tv_user_status(self):
        with (
            patch.object(APP_STORE.os, "geteuid", return_value=0),
            patch.object(APP_STORE.subprocess, "Popen") as popen,
        ):
            with self.assertRaisesRegex(RuntimeError, "non-root TV session"):
                APP_STORE.InstallTask(["limusic"], Mock()).run()
            with self.assertRaisesRegex(RuntimeError, "non-root TV session"):
                APP_STORE.read_installed_apps()
        popen.assert_not_called()

    def test_catalog_uses_shared_deck_and_confirms_with_cancel_focused(self):
        store = APP_STORE.AppStore.__new__(APP_STORE.AppStore)
        store.deck = Mock()
        store.destroy = Mock()
        store.installed = dict.fromkeys(APP_STORE.APPS, False)
        store.selected = {"limusic", "vlc"}
        store.catalog_index = len(APP_STORE.APPS)
        store.restart_ready = False
        store.install = Mock()
        store.catalog()

        store.activate()
        rows, focus, _heading, detail, _hint = store.deck.show.call_args.args
        self.assertEqual(rows[focus][0], "Cancel")
        self.assertIn("LiMusic Desktop", detail)
        self.assertIn("VLC", detail)
        self.assertIn("long time", detail)
        store.activate()
        self.assertEqual(store.page, "catalog")
        store.install.assert_not_called()

        store.activate()
        store.move(1)
        store.activate()
        store.install.assert_called_once()

    def test_install_worker_refreshes_partial_success_and_result_offers_restart(self):
        store = APP_STORE.AppStore.__new__(APP_STORE.AppStore)
        store.events = queue.Queue()
        installed = dict.fromkeys(APP_STORE.APPS, False)
        installed["bluetooth"] = True
        with (
            patch.object(APP_STORE, "InstallTask") as task,
            patch.object(APP_STORE, "read_installed_apps", return_value=installed),
            patch.object(APP_STORE, "replace_main_entries") as refresh,
        ):
            task.return_value.run.side_effect = RuntimeError("LiMusic build failed")
            store.install_worker(("limusic", "bluetooth"))
        refresh.assert_called_once_with(Path.home() / ".config/flex-launcher/config.ini", installed)
        event, data = store.events.get_nowait()
        self.assertEqual(event, "installed")
        store.selected = {"limusic", "bluetooth"}
        store.restart_ready = False
        store.deck = Mock()
        store.install_result(*data)
        rows, _focus, heading, detail, _hint = store.deck.show.call_args.args
        self.assertIn(("Restart Flex Launcher", "Reload tiles"), rows)
        self.assertEqual(heading, "Installation needs attention")
        self.assertIn("LiMusic build failed", detail)
        self.assertIn("Restart the TV session", detail)
        self.assertEqual(store.selected, {"limusic"})

    def test_restart_signals_only_flex_ancestor(self):
        store = APP_STORE.AppStore.__new__(APP_STORE.AppStore)
        store.destroy = Mock()
        with (
            patch.object(APP_STORE, "find_flex_launcher_ancestor", return_value=123),
            patch.object(APP_STORE.os, "kill") as kill,
        ):
            store.restart_launcher()
        kill.assert_called_once_with(123, APP_STORE.signal.SIGTERM)
        store.destroy.assert_called_once()

    def test_youtube_launcher_retains_chromium_browser_fallback(self):
        launcher = payload("launchers.sh", "/usr/local/bin/launch-youtube", "EOF")
        result = subprocess.run(["bash", "-n"], input=launcher, text=True, capture_output=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("command -v chromium-browser", launcher)

    def test_launcher_refresh_preserves_custom_tiles_and_replaces_managed_entries(self):
        with tempfile.TemporaryDirectory() as directory:
            config = Path(directory) / "config.ini"
            config.write_text(
                "[Main]\n"
                "Entry1=Old Jellyfin;/tmp/old.png;/usr/local/bin/launch-fladder\n"
                "Entry2=Old VLC;x;/usr/local/bin/launch-vlc\n"
                "Entry3=Custom;/tmp/custom.png;/usr/local/bin/launch-custom\n"
                "Entry4=Options;x;:submenu Options\n"
                "\n[Options]\nEntry1=Apps;/tmp/apps.png;/usr/local/bin/tv-app-store\n",
                encoding="utf-8",
            )
            config.chmod(0o640)
            APP_STORE.replace_main_entries(
                config, {"youtube": True, "limusic": True, "bluetooth": True, "vlc": True},
            )
            result = config.read_text(encoding="utf-8")
            self.assertEqual(config.stat().st_mode & 0o777, 0o640)
            self.assertIn(f"Entry4=VLC;{config.parent}/assets/icons/vlc.png;/usr/local/bin/launch-vlc", result)

        self.assertIn("Entry1=YouTube;", result)
        self.assertIn("Entry2=LiMusic;", result)
        self.assertIn("Entry3=Bluetooth Audio;", result)
        self.assertIn("Entry5=Custom;/tmp/custom.png;/usr/local/bin/launch-custom", result)
        self.assertIn("Entry6=Options;", result)
        self.assertIn("[Options]\nEntry1=Apps;/tmp/apps.png;/usr/local/bin/tv-app-store", result)
        self.assertNotIn("Old Jellyfin", result)
        self.assertNotIn("Old VLC", result)

    def test_launcher_refresh_keeps_youtube_tile_for_vacuumtube_only(self):
        with tempfile.TemporaryDirectory() as directory:
            config = Path(directory) / "config.ini"
            config.write_text("[Main]\nEntry1=Options;x;:submenu Options\n[Options]\n", encoding="utf-8")
            with patch.object(APP_STORE.shutil, "which", return_value="/usr/bin/vacuumtube") as which:
                APP_STORE.replace_main_entries(config, {"youtube": False})
            result = config.read_text(encoding="utf-8")
        which.assert_called_once_with("vacuumtube")
        self.assertIn("Entry1=YouTube;", result)
        self.assertIn("/usr/local/bin/launch-youtube", result)

    def test_launcher_refresh_rejects_a_symlinked_config(self):
        with tempfile.TemporaryDirectory() as directory:
            target = Path(directory) / "target.ini"
            text = "[Main]\nEntry1=Options;x;:submenu Options\n[Options]\n"
            target.write_text(text, encoding="utf-8")
            link = Path(directory) / "config.ini"
            link.symlink_to(target)
            with self.assertRaises(RuntimeError):
                APP_STORE.replace_main_entries(link, {"fladder": True, "youtube": True})
            self.assertEqual(target.read_text(encoding="utf-8"), text)


if __name__ == "__main__":
    unittest.main()
