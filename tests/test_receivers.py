import os
import re
import subprocess
import sys
import tempfile
import types
import unittest
from pathlib import Path
from unittest.mock import Mock, call, patch


MODULES = Path(__file__).resolve().parents[1] / "modules"
ADAPTER_PATH = "/org/bluez/hci0"
PHONE = f"{ADAPTER_PATH}/dev_12_34_56_78_9A_BC"
BLUEZ_OWNER = ":1.2"


def heredoc(module, path):
    source = (MODULES / module).read_text()
    match = re.search(
        rf"^cat > {re.escape(path)} << '(\w+)'\n(.*?)^\1$",
        source, re.MULTILINE | re.DOTALL,
    )
    if not match:
        raise AssertionError(f"Missing generated file {path} in {module}")
    return match.group(2)


class LiMusicTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.home = Path(temporary.name) / "TV user"
        self.bin = self.home / "bin"
        self.bin.mkdir(parents=True)
        self.runtime = self.home / "runtime"
        self.runtime.mkdir()
        self.cache = self.home / ".cache/tv-limusic"
        self.dest = self.home / ".local/lib/tv-limusic"
        self.env = {
            "HOME": str(self.home),
            "PATH": f"{self.bin}:/usr/bin:/bin",
            "XDG_RUNTIME_DIR": str(self.runtime),
            "WAYLAND_DISPLAY": "wayland-0",
            "WAYLAND_SOCKET": "5",
        }

    def executable(self, path, source):
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text("#!/usr/bin/env bash\n" + source)
        path.chmod(0o755)
        return path

    def run_generated(self, module, name, *args):
        script = self.bin / name
        script.write_text(heredoc(module, f"/usr/local/bin/{name}"))
        return subprocess.run(
            ["/bin/bash", str(script), *args], env=self.env, cwd=self.home,
            capture_output=True, text=True, timeout=10,
        )

    def mock_build(self):
        if os.geteuid() == 0:
            self.skipTest("LiMusic builds only as a non-root TV user")
        revision = "6b202168b2332ae38d9177e07cef9500eabc2a0d"
        self.source = self.cache / revision
        (self.source / ".git").mkdir(parents=True)
        (self.source / "native").mkdir()
        self.executable(self.bin / "git", f"echo {revision}\n")
        self.executable(self.bin / "uname", "echo aarch64\n")
        self.executable(self.bin / "getconf", "echo 64\n")
        self.executable(self.bin / "ld.lld", "exit 0\n")
        self.executable(self.bin / "pkg-config", "exit 0\n")
        self.executable(
            self.cache / "cargo/bin/rustup",
            '[[ "$*" == "run 1.100.1 rustc --version" ]]\n',
        )
        self.executable(self.cache / "cargo/bin/cargo", r'''
set -eu
[[ "$RUSTUP_TOOLCHAIN" == "1.100.1" &&
   "$CARGO_PROFILE_RELEASE_LTO" == off &&
   "$CARGO_PROFILE_RELEASE_OPT_LEVEL" == 1 &&
   "$CARGO_PROFILE_RELEASE_CODEGEN_UNITS" == 16 &&
   "$*" == "rustc --locked --release --jobs 1 --bin "*"-C link-arg=-fuse-ld=lld" ]]
if [[ "$7" == limusic-login ]]; then
    [[ "$CARGO_TARGET_DIR" == "$PWD/target" && "$8 $9" == "-p limusic-login" ]]
else
    [[ "$7" == limusic-native && "$PWD" == "${CARGO_TARGET_DIR%/target}/native" ]]
    if [[ ${FAIL_NATIVE:-0} == 1 ]]; then
        echo "native rustc mock: signal: 9, SIGKILL" >&2
        exit 101
    fi
fi
mkdir -p "$CARGO_TARGET_DIR/release"
cat > "$CARGO_TARGET_DIR/release/$7" <<'BINARY'
#!/usr/bin/env bash
if [[ ${0##*/} == limusic-native ]]; then
    [[ "$*" == "--self-check" ]] || exit 99
    echo "limusic-native 2.0.0-beta.3"
else
    [[ "$*" == "--refresh" && ! -t 0 ]] || exit 99
    exit "${LOGIN_STATUS:-3}"
fi
BINARY
chmod +x "$CARGO_TARGET_DIR/release/$7"
'''.lstrip())

    def test_build_uses_both_workspaces_and_validates_staged_pair(self):
        self.mock_build()
        result = self.run_generated("receivers.sh", "tv-build-limusic")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("limusic-native 2.0.0-beta.3", result.stdout)
        self.assertIn("build", (self.cache / "build.log").read_text())
        self.assertEqual(sorted(path.name for path in self.dest.iterdir()), ["limusic-login", "limusic-native"])
        for binary in ("limusic-login", "limusic-native"):
            self.assertTrue(os.access(self.dest / binary, os.X_OK))

    def test_failed_native_build_leaves_existing_pair_and_logs_stage(self):
        self.mock_build()
        self.env["FAIL_NATIVE"] = "1"
        for binary in ("limusic-login", "limusic-native"):
            self.executable(self.dest / binary, "echo existing\n")
        result = self.run_generated("receivers.sh", "tv-build-limusic")
        self.assertEqual(result.returncode, 101)
        log = (self.cache / "build.log").read_text()
        self.assertIn("native rustc mock: signal: 9", log)
        self.assertIn("check the kernel log for OOM", log)
        self.assertIn("failed while building the native player", log)
        for binary in ("limusic-login", "limusic-native"):
            self.assertIn("existing", (self.dest / binary).read_text())

    def test_failed_companion_startup_check_publishes_neither_binary(self):
        self.mock_build()
        self.env["LOGIN_STATUS"] = "127"
        result = self.run_generated("receivers.sh", "tv-build-limusic")
        self.assertEqual(result.returncode, 1)
        self.assertIn("login companion did not pass its startup check (exit 127", result.stdout)
        self.assertEqual(list(self.dest.iterdir()), [])

    def test_launcher_requires_both_binaries(self):
        self.executable(self.dest / "limusic-native", "exit 40\n")
        result = self.run_generated("launchers.sh", "launch-limusic")
        self.assertEqual(result.returncode, 127)
        self.assertIn("Build log:", result.stderr)

    def test_launcher_uses_x11_and_logs_player_failures(self):
        self.executable(self.dest / "limusic-login", "exit 0\n")
        self.executable(self.dest / "limusic-native", '''
[[ "$DISPLAY" == :0 && ! -v WAYLAND_DISPLAY && ! -v WAYLAND_SOCKET ]] || exit 99
echo "renderer failure for $*" >&2
exit 42
'''.lstrip())
        self.executable(self.bin / "xdotool", "exit 1\n")
        result = self.run_generated("launchers.sh", "launch-limusic", "test-link")
        self.assertEqual(result.returncode, 42, result.stderr)
        self.assertIn("launch.log", result.stderr)
        self.assertIn("renderer failure for test-link", (self.cache / "launch.log").read_text())
        self.assertFalse((self.runtime / "tv-current-app").exists())


def load_pairing():
    class DBusException(Exception):
        pass

    class ServiceObject:
        def __init__(self, bus, path):
            pass

    dbus = types.ModuleType("dbus")
    dbus.DBusException = DBusException
    dbus.Boolean = bool
    dbus.UInt32 = int
    dbus.service = types.ModuleType("dbus.service")
    dbus.service.Object = ServiceObject
    dbus.service.method = lambda *args, **kwargs: lambda method: method
    source = heredoc("receivers.sh", "/usr/local/bin/tv-bluetooth")
    namespace = {"__name__": "pairing_test"}
    with patch.object(sys, "path", sys.path.copy()), patch.dict(sys.modules, {
        "dbus": dbus,
        "dbus.service": dbus.service,
        "dbus.mainloop.glib": types.SimpleNamespace(DBusGMainLoop=Mock()),
        "gi.repository": types.SimpleNamespace(GLib=Mock()),
        "tkinter": types.SimpleNamespace(Tk=object),
        "tv_surface": types.SimpleNamespace(Deck=Mock()),
    }):
        exec(compile(source, "tv-bluetooth", "exec"), namespace)
    return types.SimpleNamespace(**namespace)


PAIRING = load_pairing()


class PairingTests(unittest.TestCase):
    def setUp(self):
        self.screen = PAIRING.Receiver.__new__(PAIRING.Receiver)
        self.screen.path = ADAPTER_PATH
        self.screen.adapter = Mock()
        self.screen.manager = Mock()
        self.screen.bus = Mock()
        self.screen.owner = BLUEZ_OWNER
        self.screen.agent = Mock()
        self.screen.pending = self.screen.approved = None
        self.screen.registered = True
        self.screen.index = 0
        self.screen.deadline = 190
        self.screen.draw = Mock()
        self.screen.devices = {}
        self.clock = patch.object(PAIRING.time, "monotonic", return_value=100)
        self.clock.start()
        self.addCleanup(self.clock.stop)
        self.accept = Mock()
        self.reject = Mock()

    def test_requires_an_active_pairing_window_and_matching_adapter(self):
        self.screen.ask("/org/bluez/hci1/dev_12_34", "123456", self.accept, self.reject)
        self.screen.deadline = 100
        self.screen.ask(PHONE, "123456", self.accept, self.reject)
        self.assertEqual(self.reject.call_count, 2)
        self.assertIsNone(self.screen.pending)

    def test_pending_confirmation_defaults_to_reject_and_cannot_be_replaced(self):
        self.screen.index = 1
        self.screen.ask(PHONE, "012345", self.accept, self.reject)
        other_reject = Mock()
        self.screen.ask(f"{ADAPTER_PATH}/dev_OTHER", "336677", Mock(), other_reject)
        other_reject.assert_called_once()
        self.assertEqual(self.screen.pending[:2], (PHONE, "012345"))
        self.assertEqual(self.screen.index, 0)
        self.screen.select(None)
        self.reject.assert_called_once()
        self.accept.assert_not_called()

    def test_cannot_accept_after_expiry_even_if_prompt_is_visible(self):
        self.screen.ask(PHONE, "123456", self.accept, self.reject)
        self.screen.index = 1
        self.screen.deadline = 100
        self.screen.select(None)
        self.accept.assert_not_called()
        self.reject.assert_called_once()
        self.assertIsNone(self.screen.approved)
        self.screen.manager.UnregisterAgent.assert_called_once()

    def test_audio_authorization_requires_bluez_owner_approved_device_and_exact_uuid(self):
        agent = PAIRING.Agent(self.screen.bus, self.screen, BLUEZ_OWNER)
        with self.assertRaises(PAIRING.Rejected):
            agent.RequestConfirmation(PHONE, 123456, self.accept, self.reject, ":1.999")
        self.assertIsNone(self.screen.pending)
        agent.RequestConfirmation(PHONE, 42, self.accept, self.reject, BLUEZ_OWNER)
        self.assertEqual(self.screen.pending[1], "000042")
        self.screen.index = 1
        self.screen.select(None)
        self.accept.assert_called_once()
        sink = "0000110B-0000-1000-8000-00805f9b34fb"
        agent.AuthorizeService(PHONE, sink, BLUEZ_OWNER)
        for device, uuid, owner in (
            (PHONE, "0000110b-eeee-ffff-1111-222222222222", BLUEZ_OWNER),
            (PHONE, sink, ":1.999"),
            (f"{ADAPTER_PATH}/dev_OTHER", sink, BLUEZ_OWNER),
        ):
            with self.assertRaises(PAIRING.Rejected):
                agent.AuthorizeService(device, uuid, owner)

    def test_trust_waits_for_bonding(self):
        self.screen.approved = PHONE
        self.screen.devices[PHONE] = {"Paired": True, "Bonded": False}
        props = Mock()
        with patch.object(PAIRING.dbus, "Interface", return_value=props, create=True):
            self.screen.finish_pairing()
            props.Set.assert_not_called()
            self.screen.devices[PHONE]["Bonded"] = True
            self.screen.finish_pairing()
            props.Set.assert_called_once_with(PAIRING.DEVICE, "Trusted", True, timeout=2)
        self.assertIsNone(self.screen.approved)
        self.assertEqual(self.screen.deadline, 0)

    def test_cleanup_disables_pairing_and_unexports_agent_even_after_dbus_errors(self):
        self.screen.ask(PHONE, None, self.accept, self.reject)
        agent = self.screen.agent
        self.screen.adapter.Set.side_effect = [PAIRING.dbus.DBusException(), None]
        self.screen.manager.UnregisterAgent.side_effect = PAIRING.dbus.DBusException()
        with patch.object(PAIRING.sys, "stderr"):
            self.screen.stop()
        self.reject.assert_called_once()
        self.assertEqual(self.screen.adapter.Set.call_args_list, [
            call(PAIRING.ADAPTER, "Discoverable", False, timeout=2),
            call(PAIRING.ADAPTER, "Pairable", False, timeout=2),
        ])
        agent.remove_from_connection.assert_called_once()
        self.assertIsNone(self.screen.agent)


if __name__ == "__main__":
    unittest.main()
