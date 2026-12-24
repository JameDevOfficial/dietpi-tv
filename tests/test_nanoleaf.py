import ast
import copy
import json
import os
import re
import socket
import socketserver
import struct
import subprocess
import sys
import tempfile
import threading
import tkinter as tk
import types
import unittest
from pathlib import Path
from time import monotonic, sleep
from unittest.mock import Mock, patch

from PIL import Image

MODULES = Path(__file__).resolve().parents[1] / "modules"


def payload(module, destination):
    source = (MODULES / f"{module}.sh").read_text()
    pattern = rf"^cat > \S*/{re.escape(destination)} << 'PYEOF'\n(.*?)\nPYEOF$"
    return re.search(pattern, source, re.MULTILINE | re.DOTALL)[1]


def load_program(module, destination, name):
    program = types.ModuleType(name)
    sys.modules[name] = program
    exec(compile(payload(module, destination), destination, "exec"), program.__dict__)
    return program


DAEMON = ast.parse(payload("nanoleaf", "nanoleaf-daemon"))
DEFAULTS = next(ast.literal_eval(node.value) for node in DAEMON.body if isinstance(node, ast.Assign)
                and isinstance(node.targets[0], ast.Name) and node.targets[0].id == "DEFAULT_CONFIG")


class LightingRequest(socketserver.StreamRequestHandler):
    def handle(self):
        data = self.rfile.readline()
        if not data:
            return
        request = json.loads(data)
        command = request["cmd"]
        service = self.server
        with service.state_lock:
            service.requests.append(request)
            response = {"ok": True}
            if command == "get_status":
                response.update(config=service.config.copy(), connected=service.connected,
                                leds=[[255, 0, 0]] * 75, led_count=75, fps=30.0,
                                effective_cap=85, load_pct=10, brownout_trips=2)
            elif service.reject_changes:
                response = {"ok": False, "error": "secret-value from daemon"}
            elif command == "update":
                service.config.update(request["patch"])
            elif command == "adjust_brightness":
                value = service.config["max_brightness"] + request["step"]
                service.config["max_brightness"] = max(20, min(100, value))
                response.update(config=service.config.copy(),
                                effective_cap=min(85, service.config["max_brightness"]),
                                connected=service.connected)
            elif command == "reset_defaults":
                service.config = copy.deepcopy(DEFAULTS)
        self.wfile.write((json.dumps(response) + "\n").encode())


class NanoleafTestCase(unittest.TestCase):
    def setUp(self):
        directory = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.enterContext(patch.dict(sys.modules))
        self.enterContext(patch.object(sys, "path", sys.path.copy()))
        self.enterContext(patch.dict(os.environ, {"HOME": str(directory), "XDG_RUNTIME_DIR": str(directory)}))
        load_program("shared-ui", "tv_ui.py", "tv_ui")
        load_program("tv-session", "tv_wallpaper.py", "tv_wallpaper")
        self.surface = load_program("tv-session", "tv_surface.py", "tv_surface")
        self.ui = load_program("nanoleaf", "tv-nanoleaf", "nanoleaf_studio_test")
        self.ui.SOCK_PATH = str(directory / "led.sock")
        self.ui.PREVIEW_PATH = str(directory / "preview.jpg")

    def start_service(self):
        service = self.enterContext(socketserver.UnixStreamServer(self.ui.SOCK_PATH, LightingRequest))
        service.config = copy.deepcopy(DEFAULTS)
        service.connected = True
        service.reject_changes = False
        service.requests = []
        service.state_lock = threading.Lock()
        thread = threading.Thread(target=service.serve_forever, kwargs={"poll_interval": .025})
        thread.start()
        self.addCleanup(thread.join)
        self.addCleanup(service.shutdown)
        return service


class ServiceTests(NanoleafTestCase):
    def test_overlay_brightness_adjusts_the_daemons_current_setting(self):
        service = self.start_service()
        overlay = load_program("control-overlay", "tv-overlay.py", "light_overlay_test")
        overlay.NANOLEAF_SOCKET = Path(service.server_address)
        lights = overlay.LightControls()
        self.assertEqual(lights.read(), (True, "mirror", 85, 85))
        with service.state_lock:
            service.config.update(mode="static", max_brightness=90)
        self.assertEqual(lights.adjust(5), ((True, "static", 95, 85), ""))
        self.assertEqual(lights.adjust(5), ((True, "static", 100, 85), ""))

    def test_existing_protocol_and_private_errors(self):
        service = self.start_service()
        self.assertEqual(self.ui.LightingService().status()["config"], DEFAULTS)
        self.assertTrue(self.ui.ipc_call({"cmd": "update", "patch": {"mode": "static"}})["ok"])
        self.assertEqual(self.ui.LightingService().status()["config"]["mode"], "static")
        with service.state_lock:
            service.reject_changes = True
        self.assertEqual(self.ui.ipc_call({"cmd": "reset_defaults"}),
                         {"error": "The lighting service rejected the request."})

    def test_foreign_socket_is_rejected_before_sending_settings(self):
        connection = Mock()
        connection.__enter__ = Mock(return_value=connection)
        connection.__exit__ = Mock()
        connection.getsockopt.return_value = struct.pack("3i", 1, os.getuid() + 1, 0)
        with patch.object(self.ui.socket, "socket", return_value=connection):
            response = self.ui.ipc_call({"cmd": "update", "patch": {"mode": "off"}})
        self.assertIn("another account", response["error"])
        connection.sendall.assert_not_called()

    def test_missing_service_can_start_once_and_spawn_failure_is_visible(self):
        service = self.ui.LightingService()
        self.assertTrue(service.status()["missing"])
        with patch.object(self.ui.subprocess, "Popen", side_effect=OSError("private path")):
            self.assertEqual(service.status(True)["error"], "Could not start the lighting service.")
        with patch.object(self.ui.subprocess, "Popen", return_value=Mock(poll=lambda: None)) as launch:
            self.assertTrue(service.status(True)["missing"])
            self.assertTrue(service.status(True)["missing"])
        self.assertEqual(launch.call_count, 1)
        launch.assert_called_with([self.ui.DAEMON], stdout=subprocess.DEVNULL,
                                  stderr=subprocess.DEVNULL, start_new_session=True)

    def test_preview_only_loads_fresh_regular_capture(self):
        image_path = Path(self.ui.PREVIEW_PATH)
        Image.new("RGB", (384, 216), "navy").save(image_path)
        self.assertEqual(self.ui.load_preview().size, (384, 216))
        os.utime(image_path, (0, 0))
        self.assertIsNone(self.ui.load_preview())
        original = image_path.rename(image_path.with_name("original.jpg"))
        os.utime(original, None)
        image_path.symlink_to(original)
        self.assertIsNone(self.ui.load_preview())


class DaemonBrightnessTests(unittest.TestCase):
    def setUp(self):
        self.enterContext(patch.dict(sys.modules, {"hid": types.ModuleType("hid"),
                                                   "mss": types.ModuleType("mss")}))
        directory = self.enterContext(tempfile.TemporaryDirectory())
        self.program = load_program("nanoleaf", "nanoleaf-daemon", "brightness_daemon_test")
        self.program.CONFIG_DIR = directory
        self.program.CONFIG_FILE = str(Path(directory) / "config.json")

    def test_dim_and_saturated_colors_scale_in_the_actual_hid_frame(self):
        strip = self.program.NanoleafUSB(2)
        strip.dev = Mock()
        strip.dev.write.return_value = 65
        original = bytes((0, 40, 100, 255, 0, 0))
        strip.brightness = 100
        self.assertEqual(strip.send_rgb(original), bytes((0, 40, 100, 230, 0, 0)))
        strip.brightness = 50
        self.assertEqual(strip.send_rgb(original), bytes((0, 20, 50, 115, 0, 0)))
        report = strip.dev.write.call_args.args[0]
        self.assertEqual(report[4:10], bytes((20, 0, 50, 0, 115, 0)))

    def test_adaptive_ceiling_caps_total_load_and_black_stays_black(self):
        strip = self.program.NanoleafUSB(2)
        strip.dev = Mock()
        strip.dev.write.return_value = 65
        strip.brightness, strip.adaptive_cap = 90, 45
        self.assertEqual(strip.send_rgb(bytes([255] * 6)), bytes([114] * 6))
        self.assertLessEqual(strip.last_load_ratio, .45)
        self.assertEqual(strip.send_rgb(bytes([60] * 6)), bytes([54] * 6))
        strip.set_adaptive_guard(False)
        self.assertEqual(strip.send_rgb(bytes([255] * 6)), bytes([207] * 6))
        self.assertEqual(strip.send_rgb(bytes(6)), bytes(6))
        self.assertEqual(strip.last_load_ratio, 0)

    def test_static_standby_and_relative_commands_acknowledge_applied_settings(self):
        daemon = self.program.NanoleafDaemon()
        daemon.device.dev = Mock()
        daemon.device.dev.write.return_value = 65
        with patch.object(daemon, "start_ipc_server"):
            thread = threading.Thread(target=daemon.run)
            thread.start()
            self.addCleanup(thread.join)
            self.addCleanup(setattr, daemon, "running", False)

            def request(cmd, **fields):
                client, server = socket.socketpair()
                with client:
                    client.sendall((json.dumps({"cmd": cmd, **fields}) + "\n").encode())
                    daemon.handle_client(server)
                    return json.loads(client.recv(65536))

            def led_output_is(color):
                deadline = monotonic() + 1
                while monotonic() < deadline:
                    if request("get_status")["leds"][0] == color:
                        return True
                    sleep(.005)
                return False

            request("update", patch={"mode": "static", "static_color": [0, 100, 40]})
            self.assertTrue(led_output_is([0, 85, 34]))
            self.assertEqual(request("adjust_brightness", step=-5)["config"]["max_brightness"], 80)
            self.assertEqual(request("adjust_brightness", step=-5)["config"]["max_brightness"], 75)
            self.assertTrue(led_output_is([0, 75, 30]))
            self.assertEqual(request("toggle_lights")["config"]["mode"], "off")
            self.assertEqual(request("adjust_brightness", step=-5)["config"]["mode"], "off")
            self.assertTrue(led_output_is([0, 0, 0]))
            self.assertEqual(request("toggle_lights")["config"]["mode"], "static")
            self.assertTrue(led_output_is([0, 70, 28]))
            self.assertEqual(json.loads(Path(self.program.CONFIG_FILE).read_text())["max_brightness"], 70)


@unittest.skipUnless(os.environ.get("TV_TEST_NANOLEAF_TK") and os.environ.get("DISPLAY"),
                     "set TV_TEST_NANOLEAF_TK=1 with an X11 display or Xvfb for real Tk")
class StudioTests(NanoleafTestCase):
    def setUp(self):
        super().setUp()
        self.service = self.start_service()
        self.enterContext(patch.object(self.ui.subprocess, "Popen", side_effect=AssertionError("real daemon spawn")))
        try:
            self.app = self.ui.NanoleafStudioApp()
        except tk.TclError as error:
            self.skipTest(f"Tk display unavailable: {error}")
        self.addCleanup(self.app.destroy)
        self.app.report_callback_exception = self.raise_callback_error
        # Bare Xvfb has no window manager to honor the fullscreen hint.
        self.app.geometry(f"{self.app.winfo_screenwidth()}x{self.app.winfo_screenheight()}+0+0")
        self.until(lambda: bool(self.app.cfg))
        self.app.focus_force()
        self.app.deck.focus_set()

    @staticmethod
    def raise_callback_error(_kind, error, traceback):
        raise error.with_traceback(traceback)

    def until(self, condition):
        deadline = monotonic() + 3
        while monotonic() < deadline:
            self.app.update()
            if condition():
                return
            sleep(.01)
        self.fail(f"Timed out on {self.app.page}: {self.app.notice or self.app.status_message}")

    def keys(self, *keys):
        for key in keys:
            self.app.deck.event_generate(f"<KeyPress-{key}>")
            self.app.update()

    def go_to(self, label):
        """Browse the current page with the same keys as a remote."""
        for _ in self.app.rows:
            if self.app.rows[self.app.index].label == label:
                return
            self.keys("Down")
        self.fail(f"Missing visible row {label!r} in {self.app.page}")

    def test_rapid_brightness_steps_accumulate_without_waiting_for_each_response(self):
        self.app.open_page("power")
        for step in (1, 1, 1, 1, -1):
            self.app.adjust(step)
        self.until(lambda: self.app.pending_change is None and not self.app.brightness_steps)
        self.assertEqual(self.app.cfg["max_brightness"], 95)
        with self.service.state_lock:
            self.assertEqual(self.service.config["max_brightness"], 95)
            self.assertEqual([request["step"] for request in self.service.requests
                              if request["cmd"] == "adjust_brightness"], [5, 5, 5, 5, -5])

    def test_mode_power_mapping_and_reset_use_dpad_and_daemon(self):
        self.assertIsInstance(self.app.deck, self.surface.Deck)
        self.keys("Return")
        self.go_to("Green LED chase")
        self.keys("KP_Enter")
        self.until(lambda: self.app.cfg["mode"] == "chase")
        self.keys("BackSpace", "Down", "Return", "Right")
        self.until(lambda: self.app.cfg["max_brightness"] == 90)
        self.keys("Down", "space")
        self.until(lambda: self.app.cfg["adaptive_guard"] is False)
        self.go_to("Reset adaptive ceiling")
        self.keys("Return")
        self.until(lambda: self.app.notice == "Adaptive ceiling reset requested.")
        self.keys("Escape")
        self.go_to("Screen capture")
        self.keys("Return", "Return")
        self.until(lambda: self.app.cfg["detect_letterbox"] is True)
        self.go_to("Capture downscale")
        self.keys("Right")
        self.until(lambda: self.app.cfg["capture_scale"] == 2.25)
        self.go_to("Sample radius")
        self.keys("Left")
        self.until(lambda: self.app.cfg["sample_range_scale"] == .75)
        self.go_to("LED zones")
        self.keys("Return")
        self.go_to("Left end")
        self.keys("Right")
        self.until(lambda: self.app.cfg["left"] == [0, 20])
        self.keys("Escape")
        self.go_to("Restore defaults?")
        self.keys("Return", "Return")
        self.assertEqual(self.app.page, "capture")
        self.assertEqual(self.app.cfg["mode"], "chase")
        self.keys("Return", "Down", "Return")
        self.until(lambda: self.app.page == "capture" and self.app.cfg == DEFAULTS)
        with self.service.state_lock:
            self.assertIn({"cmd": "reset_brownout"}, self.service.requests)
            self.assertEqual(self.service.requests.count({"cmd": "reset_defaults"}), 1)
            self.assertEqual(self.service.config, DEFAULTS)

    def test_palette_and_custom_rgb_show_previews_and_keep_failed_changes_unsaved(self):
        self.go_to("Color & tone")
        self.keys("Return", "Return")
        self.go_to("Royal Violet")
        self.assertTrue(self.app.deck.find_withtag("color_sample"))
        self.keys("Return")
        self.until(lambda: self.app.cfg["static_color"] == [168, 85, 247])
        self.keys("Escape", "Down", "Return", "Right", "Down", "Left")
        self.assertEqual(self.app.custom, [169, 84, 247])
        self.assertEqual(self.app.cfg["static_color"], [168, 85, 247])
        self.go_to("Apply color")
        with self.service.state_lock:
            self.service.reject_changes = True
        self.keys("Return")
        self.until(lambda: "rejected" in self.app.notice)
        self.assertNotIn("secret-value", self.app.deck.detail)
        self.assertEqual(self.app.cfg["static_color"], [168, 85, 247])
        with self.service.state_lock:
            self.service.reject_changes = False
        self.keys("Return")
        self.until(lambda: self.app.cfg["static_color"] == [169, 84, 247])
        self.assertEqual(self.app.cfg["mode"], "static")
        self.keys("Escape")
        self.go_to("Saturation boost")
        self.keys("Right")
        self.until(lambda: self.app.cfg["saturation_boost"] == 1.5)
        self.go_to("RGB & CMY")
        self.keys("Return", "Right")
        self.until(lambda: self.app.cfg["rgb_r"] == 105)
        self.go_to("Yellow subtract")
        self.keys("Right")
        self.until(lambda: self.app.cfg["cmy_y"] == 5)

    def test_deck_draws_readable_rows_at_the_display_size(self):
        self.go_to("Lighting mode")
        self.keys("Return")
        self.go_to("Zone mapping test")
        self.keys("Return", "Escape")
        self.until(lambda: self.app.rows[0].value == "Zone mapping test")
        deck = self.app.deck
        texts = [item for item in deck.find_all() if deck.type(item) == "text"]
        row_left = round(deck.winfo_width() * .456)
        label = next(item for item in texts if deck.itemcget(item, "text") == "Lighting mode"
                     and deck.coords(item)[0] >= row_left)
        value = next(item for item in texts if deck.itemcget(item, "text") == "Zone mapping test"
                     and deck.coords(item)[0] >= row_left)
        self.assertLess(deck.bbox(label)[2], deck.bbox(value)[0])
        for item in texts:
            bbox = deck.bbox(item)
            self.assertGreaterEqual(bbox[0], 0)
            self.assertGreaterEqual(bbox[1], 0)
            self.assertLessEqual(bbox[2], deck.winfo_width())
            self.assertLessEqual(bbox[3], deck.winfo_height())

    def test_live_preview_and_usb_reconnect_refresh_without_moving_focus(self):
        Image.new("RGB", (384, 216), "navy").save(self.ui.PREVIEW_PATH)
        self.go_to("Live preview")
        self.keys("Return")
        self.assertTrue(self.app.deck.find_withtag("capture"))
        self.assertEqual(len(self.app.deck.find_withtag("led_halo")), 75)
        with self.service.state_lock:
            self.service.connected = False
        self.until(lambda: self.app.rows[0].value == "Searching")
        self.go_to("Check connection")
        with self.service.state_lock:
            self.service.connected = True
            self.service.config["mode"] = "off"
        self.keys("Return")
        self.until(lambda: self.app.rows[0].value == "Connected")
        self.assertEqual(self.app.rows[self.app.index].label, "Check connection")
        self.assertFalse(self.app.deck.find_withtag("capture"))
        self.keys("Escape")
        self.assertEqual(self.app.rows[self.app.index].label, "Live preview")


if __name__ == "__main__":
    unittest.main()
