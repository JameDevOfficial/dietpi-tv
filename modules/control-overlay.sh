# --- In-app control overlay ---
log "Installing TV remote control overlay..."
cat > /usr/local/bin/tv-overlay.py << 'PYEOF'
#!/usr/bin/env python3
import json
import os
import re
import signal
import socket
import subprocess
import sys
import time
import tkinter as tk
import traceback
from pathlib import Path

sys.path.insert(0, "/usr/local/lib")
FOCUS, BG_CANVAS, BORDER_SUB, IVORY, STONE = "#F5FAFF", "#091323", "#304663", "#F5FAFF", "#B4C6DF"

TITLE = "TV Control Overlay"
RUNTIME_DIR = os.environ.get("XDG_RUNTIME_DIR", f"/run/user/{os.getuid()}")
PID_FILE = Path(RUNTIME_DIR) / "tv-overlay.pid"
APP_STATE_FILE = Path(RUNTIME_DIR) / "tv-current-app"
NANOLEAF_SOCKET = Path(RUNTIME_DIR) / "nanoleaf.sock"
LOG_FILE = Path("/tmp/dietpi-tv-overlay.log")


def log_event(message):
    try:
        with LOG_FILE.open("a", encoding="utf-8") as log:
            log.write(f"{time.strftime('%Y-%m-%d %H:%M:%S')} {message}\n")
    except OSError:
        pass


def command(args, timeout=2):
    try:
        return subprocess.run(args, check=False, capture_output=True, text=True, timeout=timeout)
    except (OSError, subprocess.TimeoutExpired):
        return None


def parse_cpu_counters(contents):
    try:
        fields = contents.splitlines()[0].split()
        if not fields or fields[0] != "cpu" or len(fields) < 5:
            return None
        ticks = [int(value) for value in fields[1:]]
        total = sum(ticks[:8])
        idle = ticks[3] + (ticks[4] if len(ticks) > 4 else 0)
        return (total, idle) if total >= idle else None
    except (IndexError, ValueError):
        return None


def calculate_cpu_percent(previous, current):
    if previous is None or current is None:
        return None
    total_delta = current[0] - previous[0]
    idle_delta = current[1] - previous[1]
    if total_delta <= 0 or idle_delta < 0 or idle_delta > total_delta:
        return None
    return 100.0 * (total_delta - idle_delta) / total_delta


def parse_memory_usage(contents):
    info = {}
    try:
        for line in contents.splitlines():
            fields = line.split()
            if len(fields) >= 2:
                info[fields[0].rstrip(":")] = int(fields[1])
        total = info.get("MemTotal", 0)
        available = info.get(
            "MemAvailable",
            info.get("MemFree", 0) + info.get("Buffers", 0) + info.get("Cached", 0),
        )
        if total <= 0 or available < 0:
            return None
        available = min(total, available)
        return total - available, total
    except ValueError:
        return None


def parse_soc_temperature(contents):
    try:
        milli_celsius = int(contents.strip())
    except ValueError:
        return None
    if milli_celsius < -20000 or milli_celsius > 150000:
        return None
    return milli_celsius / 1000.0


def read_cpu_counters(path="/proc/stat"):
    try:
        return parse_cpu_counters(Path(path).read_text())
    except OSError:
        return None


def read_memory_usage(path="/proc/meminfo"):
    try:
        return parse_memory_usage(Path(path).read_text())
    except OSError:
        return None


def read_soc_temperature(path="/sys/class/thermal/thermal_zone0/temp"):
    try:
        return parse_soc_temperature(Path(path).read_text())
    except OSError:
        return None


def format_resource_stats(cpu_percent, memory_usage, temperature):
    cpu = f"{cpu_percent:.0f}%" if cpu_percent is not None else "N/A"
    if memory_usage is None:
        memory = "N/A"
    else:
        used_gib, total_gib = (value / (1024 * 1024) for value in memory_usage)
        memory = f"{used_gib:.1f}/{total_gib:.1f} GiB"
    temp = f"{temperature:.1f}°C" if temperature is not None else "N/A"
    return f"CPU {cpu}   •   RAM {memory}   •   SoC {temp}"


def read_app_state():
    try:
        kind, pid = APP_STATE_FILE.read_text().strip().split("|", 1)
        return kind, int(pid)
    except (OSError, ValueError):
        return "", 0


def toggle_overlay():
    log_event("overlay toggle requested")
    try:
        pid = int(PID_FILE.read_text().strip())
        os.kill(pid, 0)
        cmdline = Path(f"/proc/{pid}/cmdline").read_bytes()
        if os.path.abspath(__file__).encode() not in cmdline:
            raise ValueError("stale overlay PID")
        log_event(f"closing overlay pid={pid}")
        os.kill(pid, signal.SIGTERM)
        return
    except (OSError, ValueError):
        pass

    try:
        with LOG_FILE.open("a", encoding="utf-8") as log:
            child = subprocess.Popen(
                [sys.executable, os.path.abspath(__file__), "--show"],
                stdin=subprocess.DEVNULL,
                stdout=subprocess.DEVNULL,
                stderr=log,
                start_new_session=True,
            )
        log_event(f"started overlay pid={child.pid} display={os.environ.get('DISPLAY', '')}")
        PID_FILE.write_text(str(child.pid))
    except (OSError, subprocess.SubprocessError) as error:
        log_event(f"failed to start overlay: {error}")


def nanoleaf_request(payload):
    if not NANOLEAF_SOCKET.exists():
        try:
            subprocess.Popen(
                ["/usr/local/bin/nanoleaf-daemon"],
                stdin=subprocess.DEVNULL,
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
                start_new_session=True,
            )
        except OSError:
            return {}

    for _ in range(5):
        try:
            with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as client:
                client.settimeout(0.5)
                client.connect(str(NANOLEAF_SOCKET))
                client.sendall((json.dumps(payload) + "\n").encode())
                response = b""
                while b"\n" not in response and len(response) < 65536:
                    chunk = client.recv(4096)
                    if not chunk:
                        break
                    response += chunk
                return json.loads(response.decode().splitlines()[0]) if response else {}
        except (OSError, ValueError, IndexError):
            time.sleep(0.1)
    return {}


class ControlOverlay(tk.Tk):
    def __init__(self):
        active = command(["xdotool", "getactivewindow"], timeout=1)
        super().__init__()
        self.withdraw()
        self.title(TITLE)
        self.configure(bg=BG_CANVAS)
        self.attributes("-topmost", True)
        self.bind("<Alt-F4>", lambda _event: self.close())
        self.bind("<Tab>", self.navigate_tab)
        self.bind("<ISO_Left_Tab>", self.navigate_tab)
        self.bind_all("<KeyPress>", self.on_key)
        self.protocol("WM_DELETE_WINDOW", self.close)

        try:
            self.target_window = int(active.stdout.strip()) if active and active.returncode == 0 else 0
        except ValueError:
            self.target_window = 0
        self.app_kind, _app_pid = read_app_state()
        self.keyboard_mode = False
        self.symbol_mode = False
        self.shift_mode = False
        self.focus_row = 0
        self.focus_col = 0
        self.button_rows = []

        self.volume = 0
        self.muted = False
        self.led_mode = "unknown"
        self.led_brightness = 0
        self.led_connected = False
        import tv_audio
        self.audio = tv_audio
        self.control_index = 0
        self.closing = False
        self.cpu_snapshot = read_cpu_counters()

        self.screen_width = self.winfo_screenwidth()
        self.screen_height = self.winfo_screenheight()
        self.panel = tk.Frame(self, bg=BG_CANVAS)
        self.panel.pack(fill="both", expand=True)
        self.page_title = tk.Label(self.panel, text="On-screen keyboard", font=("DejaVu Sans", 24, "bold"),
                                   fg=IVORY, bg=BG_CANVAS, anchor="w")
        self.message = tk.StringVar(master=self)
        self.status = tk.Label(self.panel, textvariable=self.message, font=("DejaVu Sans", 14),
                               fg="#80E8DA", bg=BG_CANVAS, anchor="w")
        self.stats = format_resource_stats(None, None, None)
        self.content = tk.Frame(self.panel, bg=BG_CANVAS)
        self.footer = tk.Label(self.panel, font=("DejaVu Sans", 13), fg=STONE, bg=BG_CANVAS, anchor="w")

        self.refresh_status()
        self.show_controls()
        self.deiconify()
        self.after(120, self.raise_overlay)
        self.after(4000, self.poll_status)
        self.after(1000, self.poll_resource_stats)
        try:
            PID_FILE.write_text(str(os.getpid()))
        except OSError:
            pass

    def raise_overlay(self):
        if self.closing:
            return
        self.deiconify()
        self.lift()
        window = command(["xdotool", "search", "--onlyvisible", "--name", f"^{TITLE}$"], timeout=1)
        if window and window.returncode == 0 and window.stdout.strip():
            window_id = window.stdout.splitlines()[-1].strip()
            if window_id.isdecimal():
                command(["wmctrl", "-ia", hex(int(window_id))], timeout=1)
        self.focus_force()
        self.focus_selected()

    def focus_selected(self):
        if not self.button_rows:
            return
        self.focus_row = max(0, min(self.focus_row, len(self.button_rows) - 1))
        row = self.button_rows[self.focus_row]
        self.focus_col = max(0, min(self.focus_col, len(row) - 1))
        for r, buttons in enumerate(self.button_rows):
            for c, button in enumerate(buttons):
                focused = r == self.focus_row and c == self.focus_col
                button.configure(
                    bg=FOCUS if focused else "#172A43",
                    fg=BG_CANVAS if focused else IVORY,
                    highlightbackground=FOCUS if focused else BORDER_SUB,
                    highlightcolor=FOCUS if focused else BORDER_SUB,
                    relief="solid" if focused else "flat",
                )
        try:
            row[self.focus_col].focus_set()
        except tk.TclError:
            pass

    def set_button_rows(self, rows):
        self.button_rows = rows
        self.focus_row = min(self.focus_row, len(rows) - 1) if rows else 0
        if rows:
            self.focus_col = min(self.focus_col, len(rows[self.focus_row]) - 1)
        self.focus_selected()

    def make_button(self, parent, label, action, row, col, font_size=17):
        button = tk.Button(
            parent,
            text=label,
            command=action,
            font=("DejaVu Sans", font_size, "bold"),
            bg="#172A43",
            fg=IVORY,
            activebackground=FOCUS,
            activeforeground=BG_CANVAS,
            highlightthickness=2,
            highlightbackground=BORDER_SUB,
            highlightcolor=FOCUS,
            bd=0,
            relief="flat",
            wraplength=max(90, int(self.screen_width / 10)),
            takefocus=0,
        )
        button.bind("<Button-1>", lambda _event, r=row, c=col: self.set_focus(r, c))
        button.bind("<Return>", lambda _event, widget=button: self.activate_button(widget))
        button.bind("<KP_Enter>", lambda _event, widget=button: self.activate_button(widget))
        for direction in ("Up", "Down", "Left", "Right"):
            button.bind(f"<{direction}>", lambda _event, value=direction: self.navigate_event(value))
        button.bind("<Tab>", self.navigate_tab)
        button.bind("<ISO_Left_Tab>", self.navigate_tab)
        return button

    def activate_button(self, button):
        button.invoke()
        return "break"

    def navigate_event(self, direction):
        self.move_focus(direction)
        return "break"

    def navigate_tab(self, event):
        step = -1 if event.state & 1 or event.keysym == "ISO_Left_Tab" else 1
        if self.keyboard_mode:
            keys = [(row, col) for row, buttons in enumerate(self.button_rows) for col in range(len(buttons))]
            self.set_focus(*keys[(keys.index((self.focus_row, self.focus_col)) + step) % len(keys)])
        else:
            self.move_focus("Up" if step < 0 else "Down")
        return "break"

    def set_focus(self, row, col):
        self.focus_row, self.focus_col = row, col
        self.focus_selected()

    def clear_content(self):
        for child in self.content.winfo_children():
            child.destroy()
        self.button_rows = []

    def resize_panel(self, height):
        margin = round(self.screen_width * .035)
        height = min(height, self.screen_height - margin)
        self.geometry(f"{self.screen_width-margin*2}x{height}+{margin}+{self.screen_height-height-margin//2}")

    def set_status(self, text):
        self.message.set(text)
        self.update_control_labels()

    def show_controls(self):
        from tv_surface import Deck
        self.keyboard_mode = False
        self.clear_content()
        self.content.pack_forget()
        self.footer.pack_forget()
        self.page_title.pack_forget()
        self.status.pack_forget()
        self.content.pack(fill="both", expand=True)
        self.message.set("")
        w = min(560, round(self.screen_height*.54))
        h = round(self.screen_height*.89)
        self.geometry(f"{w}x{h}+{self.screen_width-w-int(self.screen_width*.035)}+{(self.screen_height-h)//2}")
        self.deck = Deck(self.content, "Quick Controls", compact=True)
        self.actions = [
            (lambda d: self.change_volume(d*5), self.toggle_mute),
            (self.change_bass, lambda: self.change_bass(-self.audio.settings()["bass"])),
            (lambda d: self.change_led_brightness(d*5), self.toggle_leds),
            (lambda d: self.zoom("ctrl+plus" if d>0 else "ctrl+minus"), lambda: self.zoom("ctrl+0")),
            (None, self.show_keyboard), (None, self.open_audio_settings),
            (None, self.hide_app), (None, self.restart_app), (None, self.close)]
        self.update_control_labels()

    def open_audio_settings(self):
        self.close(restore_app=False)
        try:
            subprocess.Popen(
                ["/usr/local/bin/tv-av-settings"],
                stdin=subprocess.DEVNULL,
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
                start_new_session=True,
            )
        except OSError as error:
            log_event(f"failed to open audio settings: {error}")

    def keyboard_rows(self):
        if self.symbol_mode:
            chars = [list("!@#$%^&*()"), list("~`|{}[]<>\\"), list(";:'\"+=")]
        else:
            first = list("1234567890")
            second = list("qwertyuiop" if not self.shift_mode else "QWERTYUIOP")
            third = list("asdfghjkl" if not self.shift_mode else "ASDFGHJKL")
            fourth = list("zxcvbnm" if not self.shift_mode else "ZXCVBNM")
            chars = [first, second, third]
        if self.symbol_mode:
            fourth = list("zxcvbnm" if not self.shift_mode else "ZXCVBNM")
        fourth_row = [("Shift", "shift")] + [(char, char) for char in fourth] + [(".", "."), ("/", "/")]
        fifth = [("ABC" if self.symbol_mode else "SYM", "symbols"), (":", ":"), ("@", "@"), ("-", "-"),
                 ("_", "_"), ("?", "?"), (",", ","), ("Backspace", "BackSpace")]
        sixth = [("Tab", "Tab"), ("Space", "space"), ("Enter", "Return"), ("Hide Keyboard", "hide")]
        rows = [[(char, char) for char in row] for row in chars]
        rows.extend([fourth_row, fifth, sixth])
        return rows

    def show_keyboard(self, reset_layout=True):
        self.resize_panel(round(self.screen_height * .63))
        self.keyboard_mode = True
        self.content.pack_forget()
        self.page_title.pack(fill="x", padx=24, pady=(18, 12))
        self.footer.pack(side="bottom", fill="x", padx=24, pady=(0, 14))
        self.status.pack(side="bottom", fill="x", padx=24, pady=(4, 9))
        self.content.pack(fill="both", expand=True, padx=20)
        self.footer.configure(text="GREEN  Close overlay     •     BACK  Return to controls     •     ◀ ▶ ▲ ▼  Navigate     •     OK  Type")
        if reset_layout:
            self.symbol_mode = False
            self.shift_mode = False
        self.clear_content()
        rows = []
        self.content.grid_columnconfigure(0, weight=1)
        for row_idx, entries in enumerate(self.keyboard_rows()):
            row_frame = tk.Frame(self.content, bg=BG_CANVAS)
            self.content.grid_rowconfigure(row_idx, weight=1, uniform="keyboard")
            row_frame.grid(row=row_idx, column=0, sticky="nsew")
            row_frame.grid_propagate(False)
            row_frame.grid_rowconfigure(0, weight=1)
            row_buttons = []
            for col_idx, (label, value) in enumerate(entries):
                row_frame.grid_columnconfigure(col_idx, weight=1, uniform=f"keyboard-{row_idx}")
                button = self.make_button(
                    row_frame,
                    label,
                    lambda item=value: self.press_keyboard_key(item),
                    row_idx,
                    col_idx,
                    font_size=(18 if len(label) < 8 else 14) if self.screen_height >= 900
                    else (15 if len(label) < 8 else 12),
                )
                button.grid(row=0, column=col_idx, sticky="nsew", padx=4, pady=5)
                row_buttons.append(button)
            rows.append(row_buttons)
        self.focus_row, self.focus_col = 0, 0
        self.set_button_rows(rows)
        if reset_layout:
            self.set_status("Keys go to the text field that was active in the app")

    def press_keyboard_key(self, value):
        if value == "shift":
            self.shift_mode = not self.shift_mode
            row, col = self.focus_row, self.focus_col
            self.show_keyboard(reset_layout=False)
            self.focus_row, self.focus_col = row, col
            self.focus_selected()
            return
        if value == "symbols":
            self.symbol_mode = not self.symbol_mode
            self.show_keyboard(reset_layout=False)
            self.focus_row, self.focus_col = 4, 0
            self.focus_selected()
            return
        if value == "hide":
            self.show_controls()
            return
        if len(value) == 1 and value.isalpha() and self.shift_mode:
            value = value.upper()
        self.send_key_to_app(value)
        if self.shift_mode:
            self.shift_mode = False
            self.refresh_keyboard_labels()

    def refresh_keyboard_labels(self):
        if not self.keyboard_mode:
            return
        row, col = self.focus_row, self.focus_col
        self.show_keyboard(reset_layout=False)
        self.focus_row, self.focus_col = min(row, len(self.button_rows) - 1), col
        self.focus_selected()

    def on_key(self, event):
        key = event.keysym
        if key == "Escape":
            if self.keyboard_mode:
                self.show_controls()
            else:
                self.close()
            return "break"
        if key in ("Up", "Down", "Left", "Right"):
            self.move_focus(key)
            return "break"
        if key in ("Tab", "ISO_Left_Tab"):
            return self.navigate_tab(event)
        if key in ("Return", "KP_Enter"):
            if not self.keyboard_mode:
                self.actions[self.control_index][1]()
            elif self.button_rows:
                try:
                    self.button_rows[self.focus_row][self.focus_col].invoke()
                except (IndexError, tk.TclError):
                    pass
            return "break"
        if self.keyboard_mode:
            if key in ("BackSpace", "Delete"):
                self.send_key_to_app(key)
                return "break"
            if key == "space":
                self.send_key_to_app("space")
                return "break"
            if event.char and event.char.isprintable() and len(event.char) == 1:
                self.send_key_to_app(event.char)
                return "break"

    def move_focus(self, direction):
        if not self.keyboard_mode:
            if direction in ("Up", "Down"):
                self.control_index = (self.control_index + (1 if direction == "Down" else -1)) % len(self.actions)
                self.message.set("")
            else:
                adjust = self.actions[self.control_index][0]
                if adjust:
                    adjust(1 if direction == "Right" else -1)
            self.update_control_labels()
            return
        if not self.button_rows:
            return
        row = self.focus_row
        col = self.focus_col
        if direction == "Left":
            col = (col - 1) % len(self.button_rows[row])
        elif direction == "Right":
            col = (col + 1) % len(self.button_rows[row])
        else:
            position = (col + .5) / len(self.button_rows[row])
            row = (row + (1 if direction == "Down" else -1)) % len(self.button_rows)
            col = int(position * len(self.button_rows[row]))
        self.set_focus(row, col)

    def send_key_to_app(self, key):
        if not self.app_kind:
            self.set_status("Open a media app to use the keyboard or zoom")
            return
        if not self.target_window:
            self.set_status("No app window was active when the overlay opened")
            return
        keysyms = {
            ".": "period", "/": "slash", ":": "colon", "@": "at",
            "-": "minus", "_": "underscore", "?": "question", "\\": "backslash",
            "`": "grave", "~": "asciitilde", "|": "bar", "{": "braceleft",
            "}": "braceright", "[": "bracketleft", "]": "bracketright",
            "<": "less", ">": "greater", ";": "semicolon", "'": "apostrophe",
            '"': "quotedbl", "+": "plus", "=": "equal", "!": "exclam",
            "#": "numbersign", "$": "dollar", "%": "percent", "^": "asciicircum",
            "&": "ampersand", "*": "asterisk", "(": "parenleft", ")": "parenright",
            ",": "comma",
        }
        xkey = keysyms.get(key, key)
        active = command(["xdotool", "windowactivate", "--sync", str(self.target_window)], timeout=1)
        if not active or active.returncode != 0:
            self.set_status("Could not focus the app window")
            return
        result = command(["xdotool", "key", "--clearmodifiers", xkey], timeout=1)
        if result is None or result.returncode != 0:
            self.set_status(f"Could not send key: {key}")
        self.raise_overlay()

    def refresh_volume(self):
        self.sink = self.audio.volume_sink()
        volume = command(["pactl", "get-sink-volume", self.sink])
        mute = command(["pactl", "get-sink-mute", self.sink])
        self.channel_volumes = []
        if volume and volume.returncode == 0:
            self.channel_volumes = [int(value) for value in re.findall(r"/\s*(\d+)%", volume.stdout)]
            self.volume = max(self.channel_volumes, default=0)
        if mute and mute.returncode == 0:
            self.muted = "yes" in mute.stdout.lower()

    def refresh_status(self):
        self.refresh_volume()
        leds = nanoleaf_request({"cmd": "get_status"})
        if leds.get("ok"):
            config = leds.get("config", {})
            self.led_connected = bool(leds.get("connected"))
            self.led_mode = str(config.get("mode", "unknown"))
            self.led_brightness = int(float(config.get("max_brightness", 0)))
        else:
            self.led_connected = False

    def poll_status(self):
        if self.closing:
            return
        self.refresh_status()
        if not self.keyboard_mode:
            self.update_control_labels()
        self.after(4000, self.poll_status)

    def poll_resource_stats(self):
        if self.closing:
            return
        current_cpu = read_cpu_counters()
        cpu_percent = calculate_cpu_percent(self.cpu_snapshot, current_cpu)
        self.cpu_snapshot = current_cpu
        self.stats = format_resource_stats(cpu_percent, read_memory_usage(), read_soc_temperature())
        self.update_control_labels()
        self.after(10000, self.poll_resource_stats)

    def update_control_labels(self):
        if self.keyboard_mode or self.closing:
            return
        bass = self.audio.settings()["bass"]
        rows = [
            ("Volume", "Muted" if self.muted else f"{self.volume}%", self.volume/100),
            ("Bass", f"{bass:+d} dB", (bass+12)/18),
            ("Lights", f"{self.led_brightness}%" if self.led_mode != "off" else "Off", self.led_brightness/100)
            if self.led_connected else ("Lights", "Offline"),
            ("Zoom", "−    /    +"), ("Keyboard", "›"), ("Sound settings", "›"),
            ("Hide app", "›"), ("Restart app", "›"), ("Done", "")]
        hints = ["OK   Mute", "OK   Reset", "OK   Toggle", "OK   Reset"]
        hint = "← →  Adjust      •      " + hints[self.control_index] if self.control_index < 4 else "OK   Select"
        self.deck.show(rows, self.control_index, time.strftime("%H:%M"), self.stats, hint, self.message.get())

    def change_volume(self, step):
        new_value = max(0, min(100, self.volume + step))
        levels = [round(new_value * value / self.volume) for value in self.channel_volumes] if self.volume else [new_value]
        command(["pactl", "set-sink-volume", self.sink, *(f"{value}%" for value in levels)])
        self.refresh_volume()
        self.update_control_labels()

    def toggle_mute(self):
        command(["pactl", "set-sink-mute", self.sink, "toggle"])
        self.refresh_volume()
        self.update_control_labels()

    def change_led_brightness(self, step):
        if not self.led_connected:
            self.set_status("Nanoleaf controller is not connected")
            return
        value = max(20, min(100, self.led_brightness + step))
        response = nanoleaf_request({"cmd": "update", "patch": {"max_brightness": value}})
        if response.get("ok"):
            self.refresh_status()
            self.update_control_labels()
        else:
            self.set_status("Could not update LED brightness")

    def toggle_leds(self):
        if not self.led_connected:
            self.set_status("Nanoleaf controller is not connected")
            return
        next_mode = "mirror" if self.led_mode == "off" else "off"
        response = nanoleaf_request({"cmd": "update", "patch": {"mode": next_mode}})
        if response.get("ok"):
            self.refresh_status()
            self.update_control_labels()
        else:
            self.set_status("Could not update LED mode")

    def change_bass(self, step):
        if not self.audio.adjust("bass", step):
            self.set_status("Sound filter offline · restart TV session")
        else:
            self.message.set("")
        self.update_control_labels()

    def zoom(self, key):
        self.send_key_to_app(key)

    def hide_app(self):
        if not self.app_kind:
            self.close()
            return
        if self.target_window:
            result = command(["xdotool", "windowminimize", str(self.target_window)])
            if result is None or result.returncode != 0:
                self.set_status("Could not hide the app window")
                return
        self.close(restore_app=False)
        result = command(["wmctrl", "-l"])
        if result:
            for line in result.stdout.splitlines():
                if "flex" in line.lower():
                    window_id = line.split()[0]
                    command(["wmctrl", "-ia", window_id])
                    break

    def restart_app(self):
        kind, pid = read_app_state()
        if kind not in ("fladder", "youtube", "limusic", "vlc") or pid <= 0 or not self.target_window:
            self.set_status("No tracked media app to restart")
            return
        command(["wmctrl", "-ic", hex(self.target_window)])
        self.set_status("Closing app cleanly before restart…")
        self.restart_deadline = time.monotonic() + 10
        self.wait_for_app_exit(kind, pid, kind)

    def wait_for_app_exit(self, old_kind, old_pid, launch_kind):
        current_kind, current_pid = read_app_state()
        try:
            os.kill(old_pid, 0)
            still_running = current_kind == old_kind and current_pid == old_pid
        except OSError:
            still_running = False
        if still_running:
            if time.monotonic() >= self.restart_deadline:
                self.set_status("App did not close; restart was cancelled")
                return
            self.after(200, lambda: self.wait_for_app_exit(old_kind, old_pid, launch_kind))
            return
        executables = {
            "fladder": "/usr/local/bin/launch-fladder",
            "youtube": "/usr/local/bin/launch-youtube",
            "limusic": "/usr/local/bin/launch-limusic",
            "vlc": "/usr/local/bin/launch-vlc",
        }
        executable = executables[launch_kind]
        try:
            subprocess.Popen([executable], stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        except OSError as error:
            self.set_status(f"Could not restart app: {error}")
            return
        self.close(restore_app=False)

    def on_close_signal(self, _sig, _frame):
        self.after(0, self.close)

    def close(self, restore_app=True):
        if self.closing:
            return
        self.closing = True
        try:
            if PID_FILE.read_text().strip() == str(os.getpid()):
                PID_FILE.unlink(missing_ok=True)
        except OSError:
            pass
        self.destroy()
        if restore_app and self.target_window:
            command(["wmctrl", "-ia", hex(self.target_window)])


if __name__ == "__main__":
    if "--toggle" in sys.argv:
        toggle_overlay()
    else:
        try:
            log_event(f"opening overlay display={os.environ.get('DISPLAY', '')}")
            app = ControlOverlay()
            signal.signal(signal.SIGTERM, app.on_close_signal)
            app.mainloop()
        except Exception:
            log_event(traceback.format_exc())
            raise
PYEOF
chmod +x /usr/local/bin/tv-overlay.py
