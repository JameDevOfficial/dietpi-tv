"""Local runtime checks. Set TV_TEST_XVFB=1 to enable isolated Tk tests."""

import atexit
import gc
import importlib
import os
import re
import select
import shutil
import subprocess
import sys
import tempfile
import time
import types
import unittest
from contextlib import ExitStack
from functools import lru_cache
from pathlib import Path
from unittest.mock import Mock, patch

ROOT = Path(__file__).resolve().parents[1]
TEMP_BASE = "/tmp/opencode" if Path("/tmp/opencode").is_dir() else None
HEREDOC = re.compile(
    r"""(?<!<)<<(?P<strip>-)?[ \t]*(?P<quote>['"]?)(?P<tag>[A-Za-z_]\w*)(?P=quote)"""
    r"""(?=[ \t]*(?:#.*)?$)"""
)


def heredocs(source):
    """Yield the command, opening line number, delimiter, and literal payload."""
    lines = iter(enumerate(source.splitlines(keepends=True), 1))
    for line_number, line in lines:
        match = HEREDOC.search(line)
        if not match:
            continue
        delimiter = match["tag"]
        payload = []
        for _, body_line in lines:
            if match["strip"]:
                body_line = body_line.lstrip("\t")
            if body_line.rstrip("\n") == delimiter:
                break
            payload.append(body_line)
        else:
            raise AssertionError(f"Unterminated heredoc at line {line_number}: {delimiter}")
        yield line[:match.start()].strip(), line_number, delimiter, "".join(payload)


def sources():
    return [ROOT / "installer.sh", ROOT / "build-installer.sh",
            *sorted((ROOT / "modules").glob("*.sh"))]


def stop_xvfb(server):
    try:
        server.terminate()
        server.wait(timeout=5)
    except subprocess.TimeoutExpired:
        server.kill()
        server.wait()
    finally:
        server.stdout.close()


@lru_cache(maxsize=1)
def xvfb_session(executable):
    # Tk/Xlib can retain display resources after a window is destroyed.
    # Keep one isolated X server alive across GUI test classes in this process.
    with ExitStack() as cleanup:
        directory = Path(cleanup.enter_context(tempfile.TemporaryDirectory(prefix="tv-runtime-", dir=TEMP_BASE)))
        log_path = directory / "Xvfb.log"
        with log_path.open("w") as log:
            server = subprocess.Popen(
                [executable, "-displayfd", "1", "-screen", "0", "1280x720x24",
                 "-nolisten", "tcp", "-noreset"],
                stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=log, text=True,
            )
        cleanup.callback(stop_xvfb, server)
        ready, _, _ = select.select([server.stdout], [], [], 5)
        display = server.stdout.readline().strip() if ready else ""
        if not display.isdecimal():
            raise unittest.SkipTest(f"Xvfb failed to start: {log_path.read_text().strip()}")
        atexit.register(cleanup.pop_all().close)
        return directory, f":{display}"


class GeneratedRuntimeTests(unittest.TestCase):
    def bash(self, *args, **kwargs):
        executable = shutil.which("bash")
        if not executable:
            self.skipTest("bash unavailable")
        environment = kwargs.pop("env", os.environ).copy()
        environment.pop("BASH_ENV", None)
        environment.pop("ENV", None)
        result = subprocess.run(
            [executable, *args], capture_output=True, text=True, timeout=15,
            env=environment, **kwargs,
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stderr, "")

    def check_payloads(self, path):
        for command, line, delimiter, payload in heredocs(path.read_text()):
            origin = f"{path}:{line} ({command})"
            with self.subTest(payload=origin):
                interpreter = payload.partition("\n")[0]
                if delimiter == "PYEOF" or command.startswith("python3 ") or (
                    interpreter.startswith("#!") and "python" in interpreter
                ):
                    compile("\n" * line + payload, str(path), "exec")
                elif interpreter.startswith("#!") and re.search(r"\b(?:ba)?sh\b", interpreter):
                    self.bash("-n", input=payload)

    def test_source_shell_and_embedded_scripts_parse(self):
        for path in sources():
            with self.subTest(source=path.name):
                self.bash("-n", str(path))
                self.check_payloads(path)

    def test_fresh_bundle_shell_and_embedded_scripts_parse(self):
        with tempfile.TemporaryDirectory(dir=TEMP_BASE) as directory:
            output = Path(directory) / "install.sh"
            self.bash(
                str(ROOT / "build-installer.sh"), str(output),
                env={**os.environ, "TV_SETUP_VERSION": "0.0.0-test",
                     "TV_SETUP_GITHUB_REPOSITORY": "example/example"},
            )
            self.bash("-n", str(output))
            self.check_payloads(output)


@unittest.skipUnless(os.environ.get("TV_TEST_XVFB"), "set TV_TEST_XVFB=1 for isolated Tk tests")
class TkRuntimeTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        request = os.environ["TV_TEST_XVFB"]
        if request == "1":
            xvfb = shutil.which("Xvfb") or shutil.which("/tmp/opencode/usr/bin/Xvfb")
        else:
            xvfb = shutil.which(request)
        if not xvfb:
            raise unittest.SkipTest("Xvfb unavailable")
        try:
            cls.tk = importlib.import_module("tkinter")
            importlib.import_module("PIL.ImageTk")
        except ImportError as error:
            raise unittest.SkipTest(f"Tk runtime dependency unavailable: {error}") from error

        cls.directory, display = xvfb_session(xvfb)
        overrides = patch.dict(os.environ, {
            "DISPLAY": display, "XAUTHORITY": str(cls.directory / "Xauthority"),
        })
        overrides.start()
        cls.addClassCleanup(overrides.stop)

    def setUp(self):
        self.addCleanup(gc.collect)
        temp = tempfile.TemporaryDirectory(dir=self.directory)
        self.addCleanup(temp.cleanup)
        self.runtime_dir = Path(temp.name)
        self.enterContext(patch.dict(os.environ, {
            "HOME": temp.name, "XDG_RUNTIME_DIR": temp.name,
        }))
        self.enterContext(patch.dict(sys.modules))
        self.enterContext(patch.object(sys, "path", sys.path.copy()))
        self.load_python("shared-ui", "tv_ui.py", "tv_ui")
        self.wallpaper = self.load_python("tv-session", "tv_wallpaper.py", "tv_wallpaper")
        self.surface = self.load_python("tv-session", "tv_surface.py", "tv_surface")
        self.audio = self.load_python("tv-session", "tv_audio.py", "tv_audio")
        self.tone = {"bass": 0, "treble": 0, "output": "fixture.hdmi"}
        self.audio.settings = Mock(side_effect=lambda: self.tone.copy())
        self.audio.outputs = Mock(return_value=["fixture.hdmi", "fixture.speakers"])
        self.audio.save = Mock(side_effect=self.tone.update)
        self.audio.adjust = Mock(side_effect=self.adjust_tone)

    def adjust_tone(self, band, amount):
        self.tone[band] += amount
        return True

    def load_python(self, source, destination, name):
        path = ROOT / "modules" / f"{source}.sh"
        for command, line, _, payload in heredocs(path.read_text()):
            if command.split()[-1].endswith("/" + destination):
                module = types.ModuleType(name)
                module.__file__ = str(self.runtime_dir / destination)
                sys.modules[name] = module
                exec(compile("\n" * line + payload, str(path), "exec"), module.__dict__)
                return module
        self.fail(f"{path}: missing generated script {destination}")

    def new_window(self, factory, *args):
        window = factory.__new__(factory)
        self.addCleanup(self.destroy_window, window)
        # Tk normally logs callback exceptions and lets tests continue.
        window.report_callback_exception = self.raise_callback_exception
        factory.__init__(window, *args)
        return window

    def destroy_window(self, window):
        if getattr(window, "tk", None) is None:
            return
        try:
            exists = window.winfo_exists()
        except self.tk.TclError:
            return
        if exists:
            for callback in window.tk.splitlist(window.tk.call("after", "info")):
                window.after_cancel(callback)
            window.destroy()

    @staticmethod
    def raise_callback_exception(_kind, error, traceback):
        raise error.with_traceback(traceback)

    def key(self, window, keysym):
        window.update()
        target = window.focus_get()
        if target is None:
            window.focus_force()
            window.update()
            target = window.focus_get()
        self.assertIsNotNone(target, f"no focused widget for {keysym}")
        target.event_generate(f"<KeyPress-{keysym}>", when="now")
        window.update()

    def wait_for(self, window, predicate, description, timeout=1):
        start = time.monotonic()
        while time.monotonic() - start < timeout:
            window.update()
            if predicate():
                return time.monotonic() - start
            time.sleep(.005)
        self.fail(f"Timed out waiting for {description}")

    @staticmethod
    def text_items(deck):
        return [(deck.itemcget(item, "text"), deck.bbox(item))
                for item in deck.find_all() if deck.type(item) == "text"
                and deck.itemcget(item, "text")]

    def assert_layout(self, items, width, height):
        for index, (label, (left, top, right, bottom)) in enumerate(items):
            self.assertTrue(
                0 <= left < right <= width and 0 <= top < bottom <= height,
                f"{label!r} {(left, top, right, bottom)} outside {width}x{height}",
            )
            for other_label, (x1, y1, x2, y2) in items[:index]:
                overlaps = max(left, x1) < min(right, x2) and max(top, y1) < min(bottom, y2)
                self.assertFalse(overlaps, f"{label!r} overlaps {other_label!r}")

    def assert_deck_layout(self, deck):
        items = self.text_items(deck)
        self.assertTrue(items, "Deck did not paint text")
        self.assert_layout(items, deck.winfo_width(), deck.winfo_height())

    def test_deck_scrolls_and_repaints_on_resize(self):
        window = self.new_window(self.tk.Tk)
        window.geometry("1280x720+0+0")
        deck = self.surface.Deck(window, "System")
        rows = [(f"Option {index}", f"Value {index}", .5) for index in range(1, 15)]
        deck.show(rows, 0, "A setting", "An explanation")
        window.update()
        initial = dict(self.text_items(deck))
        self.assertIn("Option 1", initial)
        self.assertNotIn("Option 14", initial)
        self.assert_deck_layout(deck)
        deck.show(rows, 13, "Another setting", "A different explanation")
        window.geometry("960x540+0+0")
        window.update()
        scrolled = dict(self.text_items(deck))
        self.assertIn("Option 14", scrolled)
        self.assertNotIn("Option 1", scrolled)
        self.assertIn("14 / 14", scrolled)
        self.assert_deck_layout(deck)

    def test_overlay_keyboard_navigation_and_compact_layout(self):
        overlay = self.load_python("control-overlay", "tv-overlay.py", "test_overlay_runtime")
        replies = {
            ("xprop", "-root", "_NET_ACTIVE_WINDOW"): "_NET_ACTIVE_WINDOW(WINDOW): window id # 0x7b",
            ("pactl", "get-sink-volume", "@DEFAULT_SINK@"): "Volume: 27525 / 42% / -22.60 dB",
            ("pactl", "get-sink-mute", "@DEFAULT_SINK@"): "Mute: no",
        }
        overlay.command = Mock(side_effect=lambda args, **_: subprocess.CompletedProcess(
            args, 0, stdout=replies.get(tuple(args), ""),
        ))
        overlay.read_app_state = Mock(return_value=("youtube", 1))
        overlay.nanoleaf_request = Mock(return_value={})
        overlay.read_cpu_counters = Mock(return_value=None)
        overlay.read_memory_usage = Mock(return_value=None)
        overlay.read_soc_temperature = Mock(return_value=None)
        overlay.log_event = Mock()
        overlay.subprocess = types.SimpleNamespace()
        overlay.BlueZ = Mock(return_value=Mock(playback=Mock(return_value=(True, None))))
        window = self.new_window(overlay.ControlOverlay)
        self.wait_for(window, lambda: window.deck.winfo_viewable() and self.text_items(window.deck),
                      "first visible Quick Controls paint")
        self.assert_deck_layout(window.deck)
        self.assertIn("Quick Controls", dict(self.text_items(window.deck)))
        self.wait_for(window, lambda: window.volume == 42, "initial volume")
        self.wait_for(window, lambda: window.target_window == 123, "active app window")
        self.key(window, "Right")
        self.wait_for(window, lambda: window.volume == 47, "volume adjustment")
        overlay.command.assert_any_call(["pactl", "set-sink-volume", "@DEFAULT_SINK@", "47%"])

        for _ in range(4):
            self.key(window, "Down")
        self.key(window, "Return")
        self.assertTrue(window.keyboard_mode)
        widgets = [button for row in window.button_rows for button in row]
        widgets.extend([window.footer, window.status])
        bounds = []
        for widget in widgets:
            self.assertTrue(widget.winfo_ismapped(), f"hidden widget {widget['text']}")
            x = widget.winfo_rootx() - window.winfo_rootx()
            y = widget.winfo_rooty() - window.winfo_rooty()
            bounds.append((widget["text"], (x, y, x + widget.winfo_width(),
                                            y + widget.winfo_height())))
        self.assert_layout(bounds, window.winfo_width(), window.winfo_height())
        self.key(window, "Right")
        self.key(window, "Return")
        self.wait_for(window, lambda: not window.pending_jobs, "first keyboard key delivery")
        overlay.command.assert_any_call(["xdotool", "key", "--clearmodifiers", "2"], timeout=1)
        window.set_focus(4, 0)
        self.key(window, "Return")
        self.assertEqual(window.button_rows[0][0]["text"], "!")
        window.set_focus(0, 0)
        self.key(window, "Return")
        self.wait_for(window, lambda: not window.pending_jobs, "symbol key delivery")
        overlay.command.assert_any_call(
            ["xdotool", "key", "--clearmodifiers", "exclam"], timeout=1,
        )
        self.key(window, "Escape")
        self.assertFalse(window.keyboard_mode)
        self.assert_deck_layout(window.deck)

    def test_sound_navigation_adjusts_mocked_channels_and_tone(self):
        sound = self.load_python("wifi-and-screens", "tv-av-settings", "test_sound_runtime")
        replies = {"get-sink-volume": "Volume: 45% / 45%", "get-sink-mute": "Mute: no"}

        def fake_run(args, **_):
            self.assertEqual(args[0], "pactl", f"unexpected sound command: {args}")
            if args[1] == "set-sink-volume":
                replies["get-sink-volume"] = " / ".join(args[-2:])
            return subprocess.CompletedProcess(args, 0, stdout=replies.get(args[1], ""))

        run = Mock(side_effect=fake_run)
        sound.subprocess = types.SimpleNamespace(run=run, DEVNULL=subprocess.DEVNULL)
        window = self.new_window(sound.AVSettingsApp)
        window.geometry("1280x720+0+0")
        window.update()
        self.assert_deck_layout(window.deck)
        self.key(window, "Right")
        self.assertIn("50%", replies["get-sink-volume"])
        self.key(window, "Down")
        self.key(window, "Down")
        self.key(window, "Right")
        self.audio.adjust.assert_called_once_with("bass", 1)
        self.assertIn("+1 dB", dict(self.text_items(window.deck)))
        self.assert_deck_layout(window.deck)


if __name__ == "__main__":
    unittest.main()
