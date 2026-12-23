import json
import os
from pathlib import Path
import re
import stat
import subprocess
import sys
import tempfile
import types
import unittest
from unittest.mock import Mock, patch


ROOT = Path(__file__).resolve().parents[1]
SOURCE = (ROOT / "modules" / "wifi-and-screens.sh").read_text()


def load_payload(program):
    match = re.search(rf"cat > \S+/{program} << 'PYEOF'\n(.*?)\nPYEOF", SOURCE, re.S)
    if not match:
        raise AssertionError(f"Missing generated program: {program}")
    module = types.ModuleType(program)
    exec(compile(match[1], program, "exec"), module.__dict__)
    return module


class NetworkTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.directory = Path(temporary.name)

    def install(self, ethernet, *, hotplug=True, dhclient=True):
        for directory in ("etc/network/interfaces.d", "etc/sysctl.d", "etc/systemd/system",
                          "usr/local/sbin", "usr/local/bin", "bin"):
            (self.directory / directory).mkdir(parents=True, exist_ok=True)
        (self.directory / "etc/network/interfaces.d/eth0.conf").write_text(ethernet)

        def fake_command(name, script):
            command = self.directory / "bin" / name
            command.write_text("#!/bin/sh\n" + script)
            command.chmod(0o755)

        fake_command("ifquery", "echo eth0\n" if hotplug else "echo wlan0\n")
        # Hide any host dhclient for the negative case by limiting PATH.
        tools = ["awk", "cat", "chmod", "grep", "install", "mkdir", "rm", "sed"]
        for name in tools:
            path = self.directory / "bin" / name
            if not path.exists():
                path.symlink_to(Path("/usr/bin") / name)
        if dhclient:
            fake_command("dhclient", "exit 1\n")
        fake_command("systemctl", """
case "$3" in
    --property=Type) echo oneshot ;;
    --property=ExecStart) echo '{ path=/sbin/ifup ; argv[]=/sbin/ifup --allow=hotplug eth0 ; }' ;;
esac
""")
        # Redirect only installer paths; generated programs are never executed here.
        script = re.sub(r"/(?:etc|usr/local)/", lambda match: str(self.directory) + match[0], SOURCE)
        subprocess.run(["/bin/bash", "-euo", "pipefail", "-c", "log() { :; }\n" + script],
                       env={**os.environ, "PATH": str(self.directory / "bin")},
                       check=True, capture_output=True, text=True)
        return self.directory / "etc/systemd/system/ifup@eth0.service.d/tv-nonblocking.conf"

    def test_hotplug_dhcp_unit_starts_without_waiting_for_lease(self):
        dropin = self.install("allow-hotplug eth0\niface eth0 inet dhcp\n")
        self.assertEqual(dropin.read_text(), "[Service]\nType=exec\n")
        sysctl = self.directory / "etc/sysctl.d/90-tv-eth0-linkdown.conf"
        self.assertEqual(sysctl.read_text().strip(), "-net.ipv4.conf.eth0.ignore_routes_with_linkdown = 1")
        saved = self.directory / "etc/wpa_supplicant/wpa_supplicant.conf"
        self.assertIn("country=AT", saved.read_text())
        self.assertEqual(stat.S_IMODE(saved.stat().st_mode), 0o600)
        boot = (self.directory / "etc/systemd/system/tv-wifi-boot.service").read_text()
        self.assertIn("Type=exec", boot)
        self.assertIn("WantedBy=sys-subsystem-net-devices-wlan0.device", boot)
        self.assertNotIn("network-online.target", boot)
        self.assertNotIn("multi-user.target", boot)
        self.install("allow-hotplug eth0\niface eth0 inet static\n")
        self.assertFalse(dropin.exists())

    def test_only_ifupdown_dhcp_hotplug_with_dhclient_is_changed(self):
        dropin = self.install("auto eth0\niface eth0 inet dhcp\n", hotplug=False)
        self.assertFalse(dropin.exists())
        (self.directory / "bin/dhclient").unlink()
        dropin = self.install("allow-hotplug eth0\niface eth0 inet dhcp\n", dhclient=False)
        self.assertFalse(dropin.exists())

    def test_connect_atomically_replaces_and_protects_config(self):
        wifi = load_payload("tv-wifi-apply")
        wifi.WPA_CONF = self.directory / "wifi.conf"
        wifi.WPA_CONF.write_bytes(b"country=DE\nnetwork={\n}\n")
        wifi.LOCK = self.directory / "wifi.lock"
        password = " my quoted \" password "
        ssid = b'quotes"\\\nnetwork={'
        stdin = types.SimpleNamespace(buffer=Mock(read=Mock(return_value=json.dumps([ssid.hex(), password]).encode())))
        with patch.object(wifi, "supplicant_running", return_value=True), \
             patch.object(wifi, "stop_wifi"), patch.object(wifi, "start_wifi") as start, \
             patch.object(wifi, "sys", types.SimpleNamespace(stdin=stdin)), patch("builtins.print"):
            wifi.main(["connect"])
        start.assert_called_once_with(wait=True)
        saved = wifi.WPA_CONF.read_text()
        self.assertIn("country=DE\n", saved)
        self.assertIn(f"ssid={ssid.hex()}\n", saved)
        self.assertRegex(saved, r"psk=[0-9a-f]{64}\n")
        self.assertNotIn(password, saved)
        self.assertNotIn("#psk=", saved)
        self.assertEqual(stat.S_IMODE(wifi.WPA_CONF.stat().st_mode), 0o600)
        self.assertEqual(list(self.directory.glob(".tv-wifi-*")), [])

    def test_invalid_or_failed_connection_keeps_saved_config(self):
        wifi = load_payload("tv-wifi-apply")
        wifi.WPA_CONF = self.directory / "wifi.conf"
        previous = b"country=DE\nnetwork={\n}\n"
        wifi.WPA_CONF.write_bytes(previous)
        wifi.LOCK = self.directory / "wifi.lock"
        read = Mock(return_value=b'["4142","short"]')
        stdin = types.SimpleNamespace(buffer=Mock(read=read))
        with patch.object(wifi, "supplicant_running", return_value=True), \
             patch.object(wifi, "stop_wifi"), patch.object(wifi, "start_wifi") as start, \
             patch.object(wifi, "sys", types.SimpleNamespace(stdin=stdin)):
            with self.assertRaises(wifi.WifiError):
                wifi.main(["connect"])
            start.assert_not_called()
            self.assertEqual(wifi.WPA_CONF.read_bytes(), previous)
            read.return_value = b'["4142",""]'
            start.side_effect = [wifi.WifiError("No IPv4 lease"), None]
            with self.assertRaisesRegex(wifi.WifiError, "No IPv4 lease"):
                wifi.main(["connect"])
            self.assertEqual(wifi.WPA_CONF.read_bytes(), previous)
            self.assertEqual(start.call_args.kwargs, {"wait": False})

    def test_boot_starts_wifi_dhcp_in_background_with_fallback_metric(self):
        wifi = load_payload("tv-wifi-apply")
        command = Mock(return_value=subprocess.CompletedProcess([], 0, stdout=""))
        with patch.object(wifi, "run", command), \
             patch.object(wifi, "Path") as path:
            path.return_value.read_text.side_effect = OSError
            wifi.start_wifi(wait=False)
        command.assert_any_call(
            "/usr/sbin/dhcpcd", "-4", "-A", "-m", "3003", "-C", "wpa_supplicant",
            "-b", "wlan0", timeout=5,
        )
        self.assertFalse(any("status" in call.args for call in command.call_args_list))

    def test_wifi_dhcp_preserves_dns_when_ethernet_is_active(self):
        wifi = load_payload("tv-wifi-apply")
        command = Mock(return_value=subprocess.CompletedProcess([], 0, stdout=""))
        with patch.object(wifi, "run", command), \
             patch.object(wifi, "Path") as path:
            path.return_value.read_text.return_value = ""
            command.side_effect = lambda *args, **kwargs: subprocess.CompletedProcess(
                args, 0,
                stdout="default via 192.168.178.1 dev eth0\n" if args[1:5] ==
                ( "-4", "route", "show", "default") else "",
            )
            wifi.start_wifi(wait=False)
        dhcp_call = next(call for call in command.call_args_list if call.args[0] == "/usr/sbin/dhcpcd")
        self.assertIn("-C", dhcp_call.args)
        self.assertIn("resolv.conf", dhcp_call.args)

    def test_wifi_only_dhcp_keeps_resolver_hook_enabled(self):
        wifi = load_payload("tv-wifi-apply")
        command = Mock(return_value=subprocess.CompletedProcess([], 0, stdout=""))
        with patch.object(wifi, "run", command), \
             patch.object(wifi, "Path") as path:
            path.return_value.read_text.side_effect = OSError
            wifi.start_wifi(wait=False)
        dhcp_call = next(call for call in command.call_args_list if call.args[0] == "/usr/sbin/dhcpcd")
        self.assertNotIn("resolv.conf", dhcp_call.args)

    def test_wifi_ui_scrolls_and_delivers_credentials_only_on_stdin(self):
        tk = types.SimpleNamespace(Tk=object)
        surface = types.SimpleNamespace(ACCENT="", DIM="", FOCUS="", INK="", SURFACE="", TEXT="", Deck=Mock())
        ui = types.SimpleNamespace(draw_rounded_rect=Mock())
        with patch.dict(sys.modules, {"tkinter": tk, "tv_surface": surface, "tv_ui": ui, "tv_audio": Mock()}), \
             patch.object(sys, "path", sys.path.copy()):
            wifi = load_payload("tv-wifi")
            load_payload("tv-sysinfo")
            load_payload("tv-av-settings")
        scan = "BSS 01\n\tsignal: -78.00 dBm\n\tSSID: A\\x5cB\\x20\n"
        scan += "BSS 02\n\tsignal: -51.00 dBm\n\tSSID: A\\x5cB\\x20\n"
        self.assertEqual(wifi.parse_scan(scan), [(b"A\\B ", -51)])

        app = wifi.WifiTVApp.__new__(wifi.WifiTVApp)
        app.items = [(f"Network {i}".encode(), f"Network {i}", 50) for i in range(25)]
        app.mode = "list"
        app.list_idx = 0
        app.deck = Mock()
        app.status = ""
        app.message = ""
        for _ in range(19):
            app.move(1)
        self.assertEqual(app.deck.show.call_args.args[1], 19)
        self.assertEqual(len(app.deck.show.call_args.args[0]), 25)

        app.show_message = Mock()
        app.run_task = Mock(side_effect=lambda work, _finish: work())
        with patch.object(wifi, "run_cmd") as run:
            app.connect_wifi(b'A"BC', "test passphrase")
        self.assertEqual(run.call_args.args[0], ["sudo", "-n", "/usr/local/sbin/tv-wifi-apply", "connect"])
        self.assertEqual(json.loads(run.call_args.kwargs["payload"]), [b'A"BC'.hex(), "test passphrase"])

    def test_av_reads_and_changes_volume_and_mute_on_physical_sink(self):
        audio = Mock()
        with patch.dict(sys.modules, {"tkinter": types.SimpleNamespace(Tk=object),
                                      "tv_surface": types.SimpleNamespace(Deck=Mock()),
                                      "tv_audio": audio}), patch.object(sys, "path", sys.path.copy()):
            av = load_payload("tv-av-settings")
        app = av.AVSettingsApp.__new__(av.AVSettingsApp)
        app.audio = audio
        app.options = [("vol",), ("mute",)]
        app.idx = 0
        app.balance = 0
        app.wallpaper_page = ""
        app.render = Mock()
        app._output = Mock(side_effect=lambda args: "Volume: 40% / 40%" if args[1] == "get-sink-volume" else "Mute: no")
        app.set_audio = Mock()
        audio.volume_sink.return_value = "physical-hdmi"
        app.adjust(1)
        app._output.assert_any_call(["pactl", "get-sink-volume", "physical-hdmi"])
        app._output.assert_any_call(["pactl", "get-sink-mute", "physical-hdmi"])
        app.set_audio.assert_called_once_with("set-sink-volume", "physical-hdmi", "45%", "45%")
        app.idx = 1
        audio.volume_sink.return_value = "physical-speakers"
        app.on_enter(None)
        app.set_audio.assert_called_with("set-sink-mute", "physical-speakers", "toggle")

    def test_wallpaper_previews_until_confirmed_and_reloads_when_leaving(self):
        palette = types.SimpleNamespace(
            COLORS={"Forest": "#1B3029", "Graphite": "#202127", "Slate": "#242D38",
                    "Orange": "#A54412"},
            current=Mock(return_value="Graphite"), apply=Mock(),
            accent=Mock(return_value="#FF8A24"), background_path=Mock(return_value="/missing.jpg"),
        )
        modules = {"tkinter": types.SimpleNamespace(Tk=object),
                   "tv_surface": types.SimpleNamespace(Deck=Mock()),
                   "tv_audio": Mock(), "tv_wallpaper": palette}
        with patch.dict(sys.modules, modules), patch.object(sys, "path", sys.path.copy()):
            av = load_payload("tv-av-settings")
            app = av.AVSettingsApp.__new__(av.AVSettingsApp)
            app.wallpaper = None
            app.wallpaper_dirty = False
            app.wallpaper_page = ""
            app.options = [("wallpaper",)]
            app.idx = 0
            app.deck = Mock()
            app.deck.winfo_width.return_value = 1280
            app.deck.winfo_height.return_value = 720
            app.destroy = Mock()
            app.restart_session = Mock()
            app.on_enter(None)
            self.assertEqual(app.wallpaper_idx, 1)
            app.on_right(None)
            self.assertEqual(app.deck.create_rectangle.call_args.kwargs["outline"], "#FF8A24")
            app.on_enter(None)
            self.assertEqual(app.wallpaper_page, "confirm")
            app.on_back(None)
            palette.apply.assert_not_called()
            app.on_enter(None)
            palette.apply.side_effect = [OSError(), None]
            app.on_enter(None)
            self.assertEqual(app.wallpaper_page, "confirm")
            self.assertFalse(app.wallpaper_dirty)
            app.on_enter(None)
            palette.apply.assert_called_with("Slate")
            self.assertEqual(app.wallpaper_current, "Slate")
            self.assertEqual(app.wallpaper_page, "colors")
            app.render = Mock()
            with patch.object(av, "reload_flex_launcher", return_value=True) as reload:
                app.on_back(None)
                reload.assert_not_called()
                app.on_back(None)
                reload.assert_called_once_with()
            app.destroy.assert_called_once_with()
            app.restart_session.assert_not_called()


if __name__ == "__main__":
    unittest.main()
