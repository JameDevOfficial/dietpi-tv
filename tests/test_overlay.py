import gc
import os
import signal
import socket
import subprocess
import sys
import tempfile
import threading
import time
import types
import unittest
from pathlib import Path
from unittest.mock import Mock, call, mock_open, patch

if __package__:
    from . import test_tv_runtime as runtime
else:
    import test_tv_runtime as runtime


def script_payload(source, filename):
    for command, _, _, payload in runtime.heredocs((runtime.ROOT / "modules" / f"{source}.sh").read_text()):
        if command.split()[-1].strip("\"'").endswith("/" + filename):
            return payload
    raise AssertionError(f"Missing generated script {filename}")


def load_script(source, filename, name):
    module = types.ModuleType(name)
    exec(compile(script_payload(source, filename), filename, "exec"), module.__dict__)
    return module


def load_overlay():
    # Pure BlueZ tests can run on systems without Tk.
    with patch.dict(sys.modules, {"tkinter": types.SimpleNamespace(Tk=object, Canvas=object)}):
        return load_script("control-overlay", "tv-overlay.py", "overlay_fixture")


DEVICE_PATH = "/org/bluez/hci0/dev_00_11_22_33_44_55"
PLAYER_PATH = DEVICE_PATH + "/player0"
TRANSPORT_PATH = DEVICE_PATH + "/fd0"
MANAGER = "org.freedesktop.DBus.ObjectManager"


def connected_objects(overlay, player=True, status="playing"):
    objects = {
        DEVICE_PATH: {
            overlay.DEVICE: {"Connected": True, "UUIDs": [overlay.AUDIO_SOURCE]},
            overlay.CONTROLLER: {"Connected": True, "Player": PLAYER_PATH},
        },
        TRANSPORT_PATH: {
            overlay.TRANSPORT: {"Device": DEVICE_PATH, "UUID": overlay.AUDIO_SINK, "State": "active"},
        },
    }
    if player:
        objects[PLAYER_PATH] = {
            overlay.PLAYER: {
                "Device": DEVICE_PATH, "Status": status, "Position": 65000,
                "Track": {"Title": "Northern Lights", "Artist": "Aurora", "Album": "Night Sky", "Duration": 186000},
            },
        }
    return objects


class MockBlueZError(Exception):
    def get_dbus_name(self):
        return str(self)


class BlueZTests(unittest.TestCase):
    def setUp(self):
        self.overlay = load_overlay()
        self.bluez = self.overlay.BlueZ()
        self.bluez.bus = Mock()
        self.call = self.bluez.bus.call_blocking

    def test_reads_real_interfaces_and_controls_with_player_then_controller(self):
        self.call.return_value = connected_objects(self.overlay)
        available, session = self.bluez.playback("")
        self.assertTrue(available)
        self.call.assert_called_once_with("org.bluez", "/", MANAGER, "GetManagedObjects", "", (), timeout=1)
        self.assertTrue(session.active)
        self.assertEqual((session.title, session.artist, session.album), ("Northern Lights", "Aurora", "Night Sky"))
        self.assertEqual((session.position, session.duration), (65000, 186000))
        self.call.reset_mock()
        self.call.side_effect = [MockBlueZError("org.bluez.Error.NotSupported"), None]
        self.assertTrue(self.bluez.action(session, "Pause"))
        self.assertEqual(
            [call.args[1:4] for call in self.call.call_args_list],
            [(PLAYER_PATH, self.overlay.PLAYER, "Pause"), (DEVICE_PATH, self.overlay.CONTROLLER, "Pause")],
        )
        self.call.reset_mock()
        self.call.side_effect = MockBlueZError("org.freedesktop.DBus.Error.NoReply")
        self.assertFalse(self.bluez.action(session, "Next"))
        self.assertEqual(self.call.call_count, 1)

    def test_active_transport_without_metadata_and_sink_only_device(self):
        objects = connected_objects(self.overlay, player=False)
        session = self.overlay.bluez_playback(objects)
        self.assertTrue(session.active)
        self.assertEqual((session.title, session.artist, session.album, session.position, session.duration),
                         ("", "", "", None, None))
        self.assertTrue(self.bluez.action(session, "Next"))
        self.call.assert_called_once_with("org.bluez", DEVICE_PATH, self.overlay.CONTROLLER, "Next", "", (), timeout=1)
        objects[DEVICE_PATH][self.overlay.DEVICE]["UUIDs"] = [self.overlay.AUDIO_SINK]
        self.assertIsNone(self.overlay.bluez_playback(objects))
        self.assertIsNone(self.overlay.media_milliseconds(0xffffffff))

    def test_paused_player_overrides_active_transport_and_disconnect_clears_session(self):
        objects = connected_objects(self.overlay, status="paused")
        self.assertFalse(self.overlay.bluez_playback(objects).active)
        objects[DEVICE_PATH][self.overlay.DEVICE]["Connected"] = False
        self.assertIsNone(self.overlay.bluez_playback(objects))
        self.call.side_effect = MockBlueZError("org.freedesktop.DBus.Error.ServiceUnknown")
        # A successful MPRIS scan with no active players confirms playback stopped.
        with patch.object(self.overlay, "local_mpris_playback", return_value=(True, None)):
            self.assertEqual(self.bluez.playback(""), (True, None))


class RemoteBindingTests(unittest.TestCase):
    def setUp(self):
        self.enterContext(patch.object(sys, "path", sys.path.copy()))
        self.cec = load_script("x11-and-cec", "cec-x11-bridge.py", "cec_fixture")

    def actions(self, *frames):
        return list(self.cec.key_actions(
            f"TRAFFIC: [{timestamp:16d}]\t{frame}\n" for timestamp, frame in frames
        ))

    def test_green_uses_toggle_without_redirecting_navigation_keys(self):
        cec = self.cec
        self.assertEqual(
            {code: cec.KEYMAP[code] for code in ("00", "01", "02", "03", "04", "0d", "71", "72", "73")},
            {"00": "Return", "01": "Up", "02": "Down", "03": "Left", "04": "Right", "0d": "Escape",
             "71": "Tab", "72": "shift+Tab", "73": "OVERLAY"},
        )
        cec.subprocess = Mock()
        with patch("builtins.open", mock_open()):
            cec.send_key("73")
        self.assertEqual(cec.subprocess.Popen.call_args.args[0], ["/usr/local/bin/tv-overlay.py", "--toggle"])
        cec.subprocess.run.assert_not_called()

    def test_arrow_and_adjustment_holds_send_rate_limited_x11_taps(self):
        cec = self.cec
        cec.subprocess = Mock()
        cec.get_overlay_window = Mock(return_value="")
        keys = {"01": "Up", "02": "Down", "03": "Left", "04": "Right", "30": "Prior", "31": "Next"}
        for code, keysym in keys.items():
            with self.subTest(code=code):
                press = f">> 04:44:{code}"
                actions = self.actions(
                    (100, press), (300, press), (450, press), (500, press),
                    (570, press), (600, ">> 04:45"),
                )
                self.assertEqual(actions, [code, code, code])
                cec.subprocess.reset_mock()
                for action in actions:
                    cec.send_key(action)
                self.assertEqual([call.args[0] for call in cec.subprocess.run.call_args_list],
                                 [["xdotool", "key", "--clearmodifiers", keysym]] * 3)

    def test_volume_holds_repeat_without_x11_or_window_activation(self):
        cec = self.cec
        cec.adjust_volume = Mock()
        cec.subprocess = Mock()
        cec.get_overlay_window = Mock()
        for code, step in (("41", 5), ("42", -5)):
            with self.subTest(code=code):
                press = f">> 04:44:{code}"
                actions = self.actions(
                    (100, press), (300, press), (450, press), (500, press),
                    (570, press), (600, ">> 04:45"),
                )
                cec.adjust_volume.reset_mock()
                for action in actions:
                    cec.send_key(action)
                self.assertEqual(cec.adjust_volume.call_args_list, [call(step)] * 3)
        cec.subprocess.run.assert_not_called()
        cec.subprocess.check_output.assert_not_called()
        cec.get_overlay_window.assert_not_called()

    def test_volume_and_mute_target_the_current_physical_sink(self):
        cec = self.cec
        cec.subprocess = Mock()
        cec.get_overlay_window = Mock()
        audio = Mock()
        audio.volume_sink.side_effect = ("speakers", "headphones", "headphones")
        stereo = ("Volume: front-left: 32768 / 50% / -18.06 dB, "
                  "front-right: 16384 / 25% / -36.12 dB\n balance -0.50")
        audio.run.side_effect = (stereo, "", stereo, "", "")
        with patch.dict(sys.modules, {"tv_audio": audio}):
            for code in ("41", "42", "43"):
                cec.send_key(code)
        self.assertEqual(audio.run.call_args_list, [
            call("pactl", "get-sink-volume", "speakers"),
            call("pactl", "set-sink-volume", "speakers", "36045", "18022"),
            call("pactl", "get-sink-volume", "headphones"),
            call("pactl", "set-sink-volume", "headphones", "29491", "14746"),
            call("pactl", "set-sink-mute", "headphones", "toggle"),
        ])
        cec.subprocess.run.assert_not_called()
        cec.get_overlay_window.assert_not_called()

    def test_volume_is_bounded_and_unreadable_levels_are_left_alone(self):
        audio = Mock()
        audio.volume_sink.return_value = "speakers"
        read_volume = call("pactl", "get-sink-volume", "speakers")
        cases = (
            ("41", "Volume: front-left: 65000 / 99%, front-right: 32500 / 50%", ("65536", "32768")),
            ("41", "Volume: mono: 65536 / 100%", ()),
            ("42", "Volume: mono: 1000 / 2%", ("0",)),
            ("41", "Volume: front-left: 0 / 0%, front-right: 0 / 0%", ("3277", "3277")),
            ("41", "", ()),
        )
        with patch.dict(sys.modules, {"tv_audio": audio}):
            for code, volume, levels in cases:
                with self.subTest(code=code, volume=volume):
                    audio.run.reset_mock()
                    audio.run.return_value = volume
                    self.cec.send_key(code)
                    calls = [read_volume]
                    if levels:
                        calls.append(call("pactl", "set-sink-volume", "speakers", *levels))
                    self.assertEqual(audio.run.call_args_list, calls)

    def test_activation_toggles_and_media_stay_one_shot(self):
        for code in ("00", "09", "43", "44", "48", "4b", "71", "72", "73"):
            with self.subTest(code=code):
                press = f">> 04:44:{code}"
                self.assertEqual(self.actions(
                    (100, press), (450, press), (800, press),
                ), [code])
                self.assertEqual(self.actions(
                    (100, press), (200, ">> 04:45"), (300, press),
                ), [code, code])

    def test_long_back_needs_a_fresh_matching_release(self):
        self.assertEqual(self.actions(
            (100, ">> 0A:44:0D"), (500, ">> 0a:44:0d"),
            (900, ">> 0a:44:0d"), (1200, ">> 0a:44:0d"),
            (1210, "<< 0a:45"), (1220, ">> 1a:45"), (1230, ">> 04:45"),
            (1300, ">> 0a:45"), (1310, ">> 0a:45"),
        ), ["0d", "09"])
        self.assertEqual(self.actions((100, ">> 04:44:0d"), (1300, ">> 04:45")), ["0d"])
        self.assertEqual(self.actions((100, ">> 04:44:0d"), (300, ">> 04:45")), ["0d"])

    def test_missing_release_and_key_changes_do_not_keep_an_old_hold(self):
        self.assertEqual(self.actions(
            (100, ">> 04:44:01"), (450, ">> 04:44:01"),
            (2000, ">> 04:44:01"), (2100, ">> 04:44:01"),
            (2200, ">> 04:44:02"), (2300, ">> 04:44:01"),
            (2400, ">> 04:45"), (2450, ">> 04:44:01"),
        ), ["01", "01", "01", "02", "01", "01"])

    def test_only_incoming_well_formed_key_frames_change_state(self):
        self.assertEqual(self.actions(
            (100, ">> 04:44:01"), (200, "<< 04:44:02"),
            (250, ">> 04:45:00"), (300, ">> 04:44"),
            (320, ">> 04:8f"), (340, ">> 04:44:01"),
        ), ["01"])


@unittest.skipUnless(os.environ.get("TV_TEST_XVFB"), "set TV_TEST_XVFB=1 for isolated Tk tests")
class OverlayXvfbTests(unittest.TestCase):
    setUpClass = classmethod(runtime.TkRuntimeTests.setUpClass.__func__)
    raise_callback_exception = staticmethod(runtime.TkRuntimeTests.raise_callback_exception)

    def setUp(self):
        self.enterContext(patch.dict(sys.modules))
        self.enterContext(patch.object(sys, "path", sys.path.copy()))
        for source, filename in (("shared-ui", "tv_ui.py"), ("tv-session", "tv_wallpaper.py"),
                                 ("tv-session", "tv_surface.py")):
            name = filename.removesuffix(".py")
            sys.modules[name] = load_script(source, filename, name)
        sys.modules["tv_audio"] = types.SimpleNamespace(
            settings=Mock(return_value={"bass": 0}), volume_sink=Mock(return_value="@DEFAULT_SINK@"),
            tone_fraction=load_script("tv-session", "tv_audio.py", "audio_fixture").tone_fraction,
        )
        self.overlay = load_script("control-overlay", "tv-overlay.py", "overlay_fixture")
        self.overlay.read_app_state = Mock(return_value=("youtube", 1))
        self.overlay.nanoleaf_request = Mock(return_value={})
        self.overlay.command = Mock(side_effect=self.command)
        self.overlay.local_mpris_playback = Mock(return_value=(True, None))
        self.bluez = self.overlay.BlueZ()
        self.bluez.bus = Mock()
        self.bluez.bus.call_blocking.side_effect = self.bluez_call
        self.overlay.BlueZ = Mock(return_value=self.bluez)
        self.objects = {}

    @staticmethod
    def command(args, **_):
        replies = {"-root": "_NET_ACTIVE_WINDOW(WINDOW): window id # 0x7b",
                   "-id": 'WM_CLASS(STRING) = "flex-launcher", "flex-launcher"',
                   "get-sink-volume": "Volume: 27525 / 42% / -22 dB, 13763 / 21% / -40 dB",
                   "get-sink-mute": "Mute: no"}
        return subprocess.CompletedProcess(args, 0, stdout=replies.get(args[1], ""))

    def bluez_call(self, _service, _path, _interface, method, *_args, **_kwargs):
        if method == "GetManagedObjects":
            return self.objects
        return None

    def app(self):
        self.addCleanup(gc.collect)
        app = self.overlay.ControlOverlay(show=False)
        app.report_callback_exception = self.raise_callback_exception
        self.addCleanup(app.destroy)
        return app

    def wait(self, app, predicate, budget=2):
        start = time.monotonic()
        while time.monotonic() - start < budget:
            app.update()
            if predicate():
                return time.monotonic() - start
            time.sleep(.003)
        self.fail(f"Overlay did not respond within {budget:.3f}s")

    @staticmethod
    def key(app, key):
        app.focus_get().event_generate(f"<KeyPress-{key}>", when="now")
        app.update()

    def test_slow_services_do_not_block_open_navigation_or_keyboard(self):
        gate = threading.Event()
        ui_thread = threading.get_ident()

        def guarded(args, **kwargs):
            self.assertNotEqual(threading.get_ident(), ui_thread, str(args))
            if args[1] in ("get-sink-volume", "key"):
                gate.wait(5)
            return self.command(args, **kwargs)

        self.overlay.command.side_effect = guarded
        self.overlay.nanoleaf_request.side_effect = lambda _: gate.wait(5) and {}
        self.bluez.bus.call_blocking.side_effect = lambda *_a, **_kw: gate.wait(5) and {}
        app = self.app()
        self.addCleanup(gate.set)
        start = time.monotonic()
        app.toggle()
        self.wait(app, lambda: app.deck.winfo_viewable() and runtime.TkRuntimeTests.text_items(app.deck), .65)
        elapsed = time.monotonic() - start
        self.assertLess(elapsed, .65, f"first paint took {elapsed * 1000:.1f} ms")
        self.assertIsNone(app.volume)
        self.wait(app, lambda: len(app.keyboard_widgets) == len(app.KEYBOARD_SIZES))
        start = time.monotonic()
        self.key(app, "Right")
        for _ in range(4):
            self.key(app, "Down")
        self.key(app, "Return")
        self.assertTrue(app.keyboard_mode)
        self.key(app, "Right")
        self.key(app, "Return")
        self.key(app, "Right")
        elapsed = time.monotonic() - start
        self.assertEqual((app.focus_row, app.focus_col), (0, 2))
        self.assertLess(elapsed, .50, f"nine D-pad and keyboard events took {elapsed * 1000:.1f} ms")
        gate.set()
        self.wait(app, lambda: app.pending_jobs == 0)
        self.overlay.command.assert_any_call(["pactl", "set-sink-volume", "@DEFAULT_SINK@", "47%", "24%"])
        self.overlay.command.assert_any_call(["xdotool", "key", "--clearmodifiers", "2"], timeout=1)
        self.key(app, "Escape")
        self.assertFalse(app.keyboard_mode)

    def test_toast_keeps_focus_and_dpad_controls_can_dismiss_and_reopen(self):
        self.overlay.launcher_is_active = Mock(return_value=True)
        foreground = self.tk.Tk()
        self.addCleanup(foreground.destroy)
        foreground.update()
        foreground.focus_force()
        app = self.app()
        self.wait(app, lambda: not app.refreshing_media)
        self.objects = connected_objects(self.overlay)
        app.refresh_media()
        self.wait(app, lambda: app.toast is not None and app.toast.winfo_viewable())
        self.assertEqual(foreground.focus_get(), foreground)
        self.assertEqual(app.toast_card.title["text"], "Northern Lights")
        self.assertEqual(app.toast_card.artist["text"], "Aurora")
        self.assertEqual(app.toast_card.album["text"], "Night Sky")
        self.assertRegex(app.toast_card.clock["text"], r"^\d\d:\d\d$")
        self.assertEqual(app.toast_card.elapsed["text"], "1:05")
        self.assertEqual(app.toast_card.duration["text"], "3:06")
        app.toggle()
        self.wait(app, lambda: app.winfo_viewable())
        self.assertTrue(app.media_mode)
        self.assertIsNone(app.toast)
        self.assertIs(app.focus_get(), app.button_rows[0][1])
        self.assertEqual(app.focus_get().glyph, "pause")
        self.key(app, "Return")
        self.wait(app, lambda: not app.media_command_pending)
        self.bluez.bus.call_blocking.assert_any_call("org.bluez", PLAYER_PATH, self.overlay.PLAYER,
                                                     "Pause", "", (), timeout=1)
        self.key(app, "Right")
        self.assertIs(app.focus_get(), app.button_rows[0][2])
        self.assertEqual(app.focus_get().glyph, "next")
        self.key(app, "Return")
        self.wait(app, lambda: not app.media_command_pending)
        self.bluez.bus.call_blocking.assert_any_call("org.bluez", PLAYER_PATH, self.overlay.PLAYER,
                                                     "Next", "", (), timeout=1)
        self.key(app, "Escape")
        self.assertFalse(app.winfo_viewable())
        self.overlay.launcher_is_active.return_value = False
        self.wait(app, lambda: not app.launcher_focus)
        self.objects[PLAYER_PATH][self.overlay.PLAYER]["Track"]["Title"] = "The Next Song"
        app.refresh_media()
        self.wait(app, lambda: app.playback.title == "The Next Song")
        self.assertIsNone(app.toast)
        app.toggle()
        self.wait(app, lambda: app.winfo_viewable())
        for _ in range(8):
            self.key(app, "Down")
        self.key(app, "Return")
        self.assertTrue(app.media_mode)
        self.assertEqual(app.media_card.title["text"], "The Next Song")

    def test_session_supervises_one_overlay_and_green_can_start_it_without_bluez(self):
        directory = Path(self.enterContext(tempfile.TemporaryDirectory(prefix="tv-overlay-session-",
                                                                        dir=runtime.TEMP_BASE)))
        bin_dir = directory / "bin"
        bin_dir.mkdir()
        trace = directory / "trace"
        trace.touch()
        overlay_path = directory / "tv-overlay.py"
        overlay_path.write_text(script_payload("control-overlay", overlay_path.name).replace(
            "/tmp/dietpi-tv-overlay.log", str(directory / "overlay.log"),
        ))
        for source, filename in (("shared-ui", "tv_ui.py"), ("tv-session", "tv_wallpaper.py"),
                                 ("tv-session", "tv_surface.py")):
            (directory / filename).write_text(script_payload(source, filename))
        audio = directory / "tv_audio.py"
        audio.write_text(
            'def settings(): return {"bass": 0}\n'
            'def tone_fraction(_key, _value): return 0.6\n'
            'def volume_sink(): return "@DEFAULT_SINK@"\n'
        )
        # Keep the test away from any audio, Bluetooth, or Nanoleaf services on the host.
        nanoleaf = self.enterContext(socket.socket(socket.AF_UNIX, socket.SOCK_STREAM))
        nanoleaf.bind(str(directory / "nanoleaf.sock"))
        environment = dict(os.environ, HOME=str(directory), XDG_RUNTIME_DIR=str(directory),
                           XDG_CONFIG_HOME=str(directory / "config"), TEST_RUNTIME=str(directory),
                           TEST_TRACE=str(trace), TEST_PYTHON=sys.executable, TEST_OVERLAY=str(overlay_path),
                           DBUS_SESSION_BUS_ADDRESS=f"unix:path={directory}/no-session-bus",
                           DBUS_SYSTEM_BUS_ADDRESS=f"unix:path={directory}/no-system-bus",
                           PATH=f"{bin_dir}:{os.environ['PATH']}")

        def fake(name, body="exit 0"):
            path = bin_dir / name
            path.write_text(f"#!/bin/bash\n{body}\n")
            path.chmod(0o755)
            return path

        for name in ("xset", "pipewire", "wireplumber", "pipewire-pulse", "xrandr", "xsetroot", "picom",
                     "unclutter", "nanoleaf-daemon", "cec-x11-bridge.py"):
            fake(name)
        fake("pactl", "exit 1")
        fake("systemctl", "exit 1")
        fake("openbox-session", 'printf "openbox\\n" >> "$TEST_TRACE"')
        fake("flex-launcher", "exec sleep 30")
        launcher = fake("tv-overlay.py", """
if [[ "$1" == --daemon ]]; then
    printf 'daemon %s\\n' "$$" >> "$TEST_TRACE"
fi
exec "$TEST_PYTHON" "$TEST_OVERLAY" "$@"
""")
        xinit = script_payload("session-finish", ".xinitrc").replace('"/run/user/$(id -u)"', '"$TEST_RUNTIME"')
        xinit = xinit.replace("/usr/local/lib/tv_audio.py", str(audio))
        for path in (launcher, bin_dir / "nanoleaf-daemon", bin_dir / "cec-x11-bridge.py"):
            xinit = xinit.replace(f"/usr/local/bin/{path.name}", str(path))
        xinit_path = directory / "xinitrc"
        xinit_path.write_text(xinit)

        def invoke(argument):
            subprocess.run([sys.executable, str(overlay_path), argument], env=environment, timeout=3, check=True)

        def wait_until(predicate):
            deadline = time.monotonic() + 8
            while time.monotonic() < deadline:
                if result := predicate():
                    return result
                time.sleep(.025)
            log = directory / "overlay.log"
            self.fail(f"Overlay session timed out: {trace.read_text()}; {log.read_text() if log.exists() else ''}")

        def daemon_pids():
            return [int(line.split()[1]) for line in trace.read_text().splitlines() if line.startswith("daemon ")]

        def ready_socket():
            try:
                return next(directory.glob("tv-overlay-*.sock")).stat()
            except (StopIteration, FileNotFoundError):
                return None

        def socket_identity():
            state = ready_socket()
            return (state.st_ino, state.st_ctime_ns) if state else None

        session = subprocess.Popen(["bash", str(xinit_path)], env=environment, start_new_session=True,
                                   stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)

        def cleanup():
            invoke("--stop")
            try:
                os.killpg(session.pid, signal.SIGTERM)
            except ProcessLookupError:
                pass
            session.wait(timeout=5)

        self.addCleanup(cleanup)
        first = wait_until(socket_identity)
        self.assertEqual(trace.read_text().splitlines()[0], "openbox")
        first_pid, = daemon_pids()
        invoke("--daemon")  # A second launch cannot bind or replace the resident daemon.
        invoke("--toggle")
        invoke("--toggle")
        self.assertEqual(socket_identity(), first)

        os.kill(first_pid, signal.SIGKILL)
        wait_until(lambda: len(daemon_pids()) >= 2 and socket_identity() not in (None, first))
        self.assertNotEqual(first_pid, daemon_pids()[-1])

        session.terminate()
        self.assertEqual(session.wait(timeout=5), 143)
        wait_until(lambda: not ready_socket())

        invoke("--toggle")  # No session daemon: launch the same singleton on demand.
        fallback = wait_until(socket_identity)
        invoke("--daemon")
        self.assertEqual(socket_identity(), fallback)
        invoke("--stop")
        wait_until(lambda: not ready_socket())
