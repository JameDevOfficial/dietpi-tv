# --- In-app control overlay ---
log "Installing TV remote control overlay..."
cat > /usr/local/bin/tv-overlay.py << 'PYEOF'
#!/usr/bin/env python3
import fcntl
import os
import re
import socket
import subprocess
import sys
import time
from pathlib import Path

RUNTIME_DIR = os.environ.get("XDG_RUNTIME_DIR", f"/run/user/{os.getuid()}")
display = re.sub(r"^unix/?:", ":", os.environ.get("DISPLAY", ":0"))
display = re.sub(r"\.\d+$", "", display)
display = re.sub(r"[^a-zA-Z0-9._-]", "_", display)
OVERLAY_SOCKET = Path(RUNTIME_DIR) / f"tv-overlay-{display}.sock"
OVERLAY_LOCK = OVERLAY_SOCKET.with_suffix(".lock")
LOG_FILE = Path("/tmp/dietpi-tv-overlay.log")


def log_event(message):
    try:
        with LOG_FILE.open("a", encoding="utf-8") as log:
            log.write(f"{time.strftime('%Y-%m-%d %H:%M:%S')} {message}\n")
    except OSError:
        pass


def request_overlay(message):
    try:
        with socket.socket(socket.AF_UNIX, socket.SOCK_DGRAM) as client:
            client.setblocking(False)
            client.sendto(message, str(OVERLAY_SOCKET))
        return True
    except OSError:
        return False


def toggle_overlay():
    if request_overlay(b"toggle"):
        return
    try:
        with LOG_FILE.open("a", encoding="utf-8") as log:
            subprocess.Popen(
                [sys.executable, os.path.abspath(__file__), "--show"],
                stdin=subprocess.DEVNULL,
                stdout=subprocess.DEVNULL,
                stderr=log,
                start_new_session=True,
            )
    except (OSError, subprocess.SubprocessError) as error:
        log_event(f"failed to start overlay: {error}")


def stop_overlay():
    if request_overlay(b"stop"):
        return
    try:
        # If the daemon was killed before cleanup, remove its socket only
        # while holding the same lock used to publish a new one.
        with OVERLAY_LOCK.open("a") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            OVERLAY_SOCKET.unlink(missing_ok=True)
    except OSError:
        pass


# The Green key normally sends one datagram. Avoid loading Tk on that path.
if __name__ == "__main__":
    if "--toggle" in sys.argv:
        toggle_overlay()
        sys.exit()
    if "--stop" in sys.argv:
        stop_overlay()
        sys.exit()


import json
import ctypes
import ctypes.util
import queue
import signal
import tkinter as tk
import traceback
from concurrent.futures import ThreadPoolExecutor
from typing import NamedTuple

sys.path.insert(0, "/usr/local/lib")
FOCUS, BG_CANVAS, BORDER_SUB, IVORY, STONE = "#F5FAFF", "#091323", "#304663", "#F5FAFF", "#B4C6DF"

TITLE = "TV Control Overlay"
APP_STATE_FILE = Path(RUNTIME_DIR) / "tv-current-app"
NANOLEAF_SOCKET = Path(RUNTIME_DIR) / "nanoleaf.sock"
ACCENT = "#80E8DA"
BLUEZ = "org.bluez"
PLAYER = f"{BLUEZ}.MediaPlayer1"
TRANSPORT = f"{BLUEZ}.MediaTransport1"
CONTROLLER = f"{BLUEZ}.MediaControl1"
DEVICE = f"{BLUEZ}.Device1"
AUDIO_SOURCE = "0000110a-0000-1000-8000-00805f9b34fb"
AUDIO_SINK = "0000110b-0000-1000-8000-00805f9b34fb"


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
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as client:
            client.settimeout(0.6)
            try:
                client.connect(str(NANOLEAF_SOCKET))
            except OSError:
                time.sleep(0.1)
                continue
            try:
                client.sendall((json.dumps(payload) + "\n").encode())
                response = b""
                while b"\n" not in response and len(response) < 65536:
                    chunk = client.recv(4096)
                    if not chunk:
                        break
                    response += chunk
                return json.loads(response.decode().splitlines()[0]) if response else {}
            except (OSError, ValueError, IndexError):
                # The daemon may already have applied a relative adjustment.
                return {}
    return {}


def media_milliseconds(value):
    # AVRCP uses UINT32_MAX for an unknown position or duration.
    return int(value) if isinstance(value, int) and 0 <= value < 0xffffffff else None


def media_time(milliseconds):
    if milliseconds is None:
        return "—:—"
    minutes, seconds = divmod(milliseconds // 1000, 60)
    if minutes >= 60:
        return f"{minutes // 60}:{minutes % 60:02d}:{seconds:02d}"
    return f"{minutes}:{seconds:02d}"


def media_text(value):
    return " ".join(str(value).split())[:240] if isinstance(value, str) else ""


def media_source_label(session):
    if session.device == "mpris":
        return "Local player"
    if session.device.startswith("/org/bluez/") or session.device:
        return "Bluetooth audio"
    return "Media player"


class Playback(NamedTuple):
    device: str
    player: str
    controller: str
    status: str
    title: str
    artist: str
    album: str
    position: int | None
    duration: int | None

    @property
    def active(self):
        return self.status == "playing"


def bluez_playback(objects, preferred=""):
    candidates = {}
    for interfaces in objects.values():
        transport = interfaces.get(TRANSPORT, {})
        device = str(transport.get("Device", ""))
        uuid = str(transport.get("UUID", "")).lower()
        uuids = {str(value).lower() for value in objects.get(device, {}).get(DEVICE, {}).get("UUIDs", ())}
        # MediaControl/Player describe the remote source. A transport can also
        # belong to headphones; don't treat a sink-only device as an input.
        if (device and uuid in (AUDIO_SOURCE, AUDIO_SINK)
                and not (AUDIO_SINK in uuids and AUDIO_SOURCE not in uuids)):
            candidates[device] = candidates.get(device, False) or transport.get("State") == "active"

    players = {}
    for path, interfaces in objects.items():
        if PLAYER in interfaces:
            player = interfaces[PLAYER]
            device = str(player.get("Device") or str(path).rpartition("/")[0])
            if device:
                players.setdefault(device, {})[str(path)] = player
                candidates.setdefault(device, False)

    sessions = []
    for device, streaming in candidates.items():
        interfaces = objects.get(device, {})
        if not interfaces.get(DEVICE, {}).get("Connected", True):
            continue
        control = interfaces.get(CONTROLLER, {})
        device_players = players.get(device, {})
        player_path = str(control.get("Player", ""))
        if player_path not in device_players:
            player_path = max(device_players, key=lambda path: device_players[path].get("Status") == "playing",
                              default="")
        player = device_players.get(player_path, {})
        status = str(player.get("Status") or ("playing" if streaming else "stopped"))
        track = player.get("Track") or {}
        sessions.append(Playback(
            device, player_path, device if control.get("Connected") else "", status,
            media_text(track.get("Title")), media_text(track.get("Artist")),
            media_text(track.get("Album")), media_milliseconds(player.get("Position")),
            media_milliseconds(track.get("Duration")) or None,
        ))
    return max(sessions, key=lambda session: (session.active, session.device == preferred, bool(session.player)),
               default=None)


class BlueZ:
    def __init__(self):
        self.bus = None

    def call(self, path, interface, method):
        if self.bus is None:
            import dbus
            self.bus = dbus.SystemBus()
        return self.bus.call_blocking(BLUEZ, path, interface, method, "", (), timeout=1)

    def playback(self, preferred):
        session = None
        bluez_available = False
        try:
            objects = self.call("/", "org.freedesktop.DBus.ObjectManager", "GetManagedObjects")
            bluez_available = True
            session = bluez_playback(objects, preferred)
            if session and session.status not in ("playing", "paused"):
                session = None
            if session and session.active:
                return True, session
        except Exception as error:
            # BlueZ and python3-dbus are optional on installations without Bluetooth.
            if isinstance(error, (ImportError, OSError)) or hasattr(error, "get_dbus_name"):
                pass
            else:
                raise
        available, local = local_mpris_playback()
        if local and local.active:
            return True, local
        if session:
            return True, session
        return available or bluez_available, local

    def action(self, session, action):
        if session.device == "mpris":
            try:
                import dbus
                bus = dbus.SessionBus()
                player = bus.get_object(session.player, "/org/mpris/MediaPlayer2")
                dbus.Interface(player, "org.mpris.MediaPlayer2.Player").__getattr__(action)(timeout=.7)
                return True
            except Exception:
                return False
        for path, interface in ((session.player, PLAYER), (session.controller, CONTROLLER)):
            if not path:
                continue
            try:
                self.call(path, interface, action)
                return True
            except Exception as error:
                if isinstance(error, (ImportError, OSError)):
                    return False
                if not hasattr(error, "get_dbus_name"):
                    raise
                if error.get_dbus_name() not in (
                    "org.bluez.Error.NotSupported", "org.freedesktop.DBus.Error.UnknownMethod",
                    "org.freedesktop.DBus.Error.UnknownObject", "org.freedesktop.DBus.Error.UnknownInterface",
                ):
                    return False
        return False


def local_mpris_playback():
    """Read ordinary desktop players from the TV user's session bus."""
    try:
        import dbus
        bus = dbus.SessionBus()
        names = bus.get_object("org.freedesktop.DBus", "/org/freedesktop/DBus")
        names = names.ListNames(timeout=.7)
        players = []
        for name in names:
            if not str(name).startswith("org.mpris.MediaPlayer2."):
                continue
            try:
                obj = bus.get_object(name, "/org/mpris/MediaPlayer2")
                props = dbus.Interface(obj, "org.freedesktop.DBus.Properties")
                status = str(props.Get("org.mpris.MediaPlayer2.Player", "PlaybackStatus", timeout=.7)).lower()
                metadata = props.Get("org.mpris.MediaPlayer2.Player", "Metadata", timeout=.7)
                duration = int(metadata["mpris:length"]) // 1000 if metadata.get("mpris:length") else None
                position = props.Get("org.mpris.MediaPlayer2.Player", "Position", timeout=.7)
                players.append(Playback(
                    "mpris", str(name), "", status,
                    media_text(metadata.get("xesam:title")),
                    media_text(", ".join(str(value) for value in metadata.get("xesam:artist", ()))
                               if metadata.get("xesam:artist") else ""),
                    media_text(metadata.get("xesam:album")), int(position) // 1000, duration,
                ))
            except Exception:
                continue
        players = [player for player in players if player.status in ("playing", "paused")]
        return (True, max(players, key=lambda player: player.active)) if players else (True, None)
    except Exception as error:
        if isinstance(error, (ImportError, OSError)) or hasattr(error, "get_dbus_name"):
            return False, None
        raise


def media_theme():
    accent, path = ACCENT, None
    try:
        import tv_wallpaper
        candidate = tv_wallpaper.accent()
        if isinstance(candidate, str) and re.fullmatch(r"#[a-fA-F0-9]{6}", candidate):
            accent = candidate
        path = tv_wallpaper.background_path()
    except (ImportError, AttributeError, OSError, ValueError):
        pass
    if path:
        try:
            from PIL import Image, ImageEnhance, ImageOps
            with Image.open(path) as source:
                source.draft("RGB", (384, 216))
                artwork = ImageOps.fit(source.convert("RGB"), (144, 144))
            return accent, ImageEnhance.Brightness(artwork).enhance(.83)
        except (ImportError, OSError, ValueError):
            pass
    return accent, None


def palette_background():
    try:
        import tv_wallpaper
        name = tv_wallpaper.current()
        color = tv_wallpaper.COLORS[name]
        return color if re.fullmatch(r"#[a-fA-F0-9]{6}", color) else BG_CANVAS
    except (ImportError, AttributeError, KeyError, OSError, ValueError):
        return BG_CANVAS


def button_palette():
    try:
        import tv_wallpaper
        colors = tv_wallpaper.button_palette()
        if (isinstance(colors, tuple) and len(colors) == 3
                and all(isinstance(value, str) and re.fullmatch(r"#[a-fA-F0-9]{6}", value)
                        for value in colors)):
            return colors
    except (ImportError, AttributeError, KeyError, OSError, ValueError):
        pass
    return "#172A43", FOCUS, "#80E8DA"


def subtle_surface(color):
    try:
        channels = [int(color[index:index+2], 16) for index in (1, 3, 5)]
        return "#" + "".join(f"{min(255, value + 9):02x}" for value in channels)
    except (TypeError, ValueError):
        return "#172A43"


def active_window():
    result = command(["xprop", "-root", "_NET_ACTIVE_WINDOW"], timeout=.5)
    match = re.search(r"window id #\s*(0x[0-9a-f]+|\d+)", result.stdout, re.IGNORECASE) if result and result.returncode == 0 else None
    try:
        return int(match.group(1), 0) if match else 0
    except ValueError:
        return 0


def launcher_is_active():
    """Match Flex's X11 class, not a title substring that could be a video."""
    window = active_window()
    if not window:
        return False
    result = command(["xprop", "-id", hex(window), "WM_CLASS"], timeout=.5)
    return bool(result and result.returncode == 0 and
                re.search(r'"flex-launcher"', result.stdout, re.IGNORECASE))


def set_passive_window_shape(window, rectangles, empty_input=True):
    """Set an X11 bounding shape; optionally keep the window's normal hit area."""
    try:
        x11 = ctypes.CDLL(ctypes.util.find_library("X11"))
        xext = ctypes.CDLL(ctypes.util.find_library("Xext"))
        x11.XOpenDisplay.restype = ctypes.c_void_p
        x11.XCloseDisplay.argtypes = [ctypes.c_void_p]
        x11.XFlush.argtypes = [ctypes.c_void_p]
        x11.XQueryTree.argtypes = [
            ctypes.c_void_p, ctypes.c_ulong, ctypes.POINTER(ctypes.c_ulong),
            ctypes.POINTER(ctypes.c_ulong), ctypes.POINTER(ctypes.POINTER(ctypes.c_ulong)),
            ctypes.POINTER(ctypes.c_uint),
        ]
        x11.XQueryTree.restype = ctypes.c_int
        x11.XFree.argtypes = [ctypes.c_void_p]
        display = x11.XOpenDisplay(None)
        if not display:
            return False
        root, parent = ctypes.c_ulong(), ctypes.c_ulong()
        children = ctypes.POINTER(ctypes.c_ulong)()
        child_count = ctypes.c_uint()
        if not x11.XQueryTree(display, int(window), ctypes.byref(root), ctypes.byref(parent),
                              ctypes.byref(children), ctypes.byref(child_count)):
            x11.XCloseDisplay(display)
            return False
        if children:
            x11.XFree(children)
        if not parent.value or parent.value == int(window):
            x11.XCloseDisplay(display)
            return False
        event_base, error_base = ctypes.c_int(), ctypes.c_int()
        xext.XShapeQueryExtension.argtypes = [ctypes.c_void_p, ctypes.POINTER(ctypes.c_int),
                                               ctypes.POINTER(ctypes.c_int)]
        if not xext.XShapeQueryExtension(display, ctypes.byref(event_base), ctypes.byref(error_base)):
            x11.XCloseDisplay(display)
            return False
        class XRectangle(ctypes.Structure):
            _fields_ = [("x", ctypes.c_short), ("y", ctypes.c_short),
                        ("width", ctypes.c_ushort), ("height", ctypes.c_ushort)]
        xext.XShapeCombineRectangles.argtypes = [
            ctypes.c_void_p, ctypes.c_ulong, ctypes.c_int, ctypes.c_int, ctypes.c_int,
            ctypes.POINTER(XRectangle), ctypes.c_int, ctypes.c_int, ctypes.c_int,
        ]
        rects = [XRectangle(int(x), int(y), int(w), int(h))
                 for x, y, w, h in rectangles if int(w) > 0 and int(h) > 0]
        if not rects:
            x11.XCloseDisplay(display)
            return False
        array = (XRectangle * len(rects))(*rects)
        xids = [int(window)]
        if parent.value != root.value:
            xids.insert(0, parent.value)
        for xid in xids:
            xext.XShapeCombineRectangles(display, int(xid), 0, 0, 0, array, len(rects), 0, 0)
            if empty_input:
                xext.XShapeCombineRectangles(display, int(xid), 2, 0, 0, None, 0, 0, 0)
        x11.XFlush(display)
        x11.XCloseDisplay(display)
        return True
    except (OSError, AttributeError, TypeError, ValueError):
        return False


def rounded_rectangles(width, height, radius):
    radius = min(radius, width // 2, height // 2)
    rectangles = []
    for y in range(height):
        inset = 0
        if y < radius:
            inset = round(radius - (radius * radius - (radius-y-.5) ** 2) ** .5)
        elif y >= height-radius:
            dy = y - (height-radius)
            inset = round(radius - (radius * radius - (dy+.5) ** 2) ** .5)
        rectangles.append((inset, y, max(1, width - inset * 2), 1))
    return rectangles


def set_rounded_passive_shape(window, width, height, radius=18):
    """Give the passive card true rounded X11 corners and no input region."""
    rectangles = rounded_rectangles(width, height, radius)
    return set_passive_window_shape(window, rectangles)


class TransportButton(getattr(tk, "Canvas", object)):
    """Round vector transport control with a concise semantic label."""
    def __init__(self, parent, label, action, glyph, **kwargs):
        self.label = label
        self.action = action
        self.glyph = glyph
        self.glyph_color = kwargs.pop("fg", IVORY)
        self.border_color = kwargs.pop("highlightbackground", "#172A43")
        super().__init__(parent, width=76, height=76, highlightthickness=0,
                         bd=0, takefocus=0, **kwargs)
        self.bind("<Configure>", self.paint)
        self.bind("<Button-1>", self.click)
        self.bind("<Return>", self.activate)
        self.bind("<space>", self.activate)
        self.paint()

    def configure(self, cnf=None, **kwargs):
        if "fg" in kwargs:
            self.glyph_color = kwargs.pop("fg")
        if "highlightbackground" in kwargs:
            self.border_color = kwargs.pop("highlightbackground")
        kwargs.pop("activebackground", None)
        kwargs.pop("highlightcolor", None)
        kwargs.pop("relief", None)
        result = super().configure(cnf, **kwargs)
        if hasattr(self, "_painted"):
            self.after_idle(self.paint)
        return result

    config = configure

    def invoke(self):
        self.action()

    def click(self, _event):
        self.focus_set()
        self.invoke()
        return "break"

    def activate(self, _event):
        self.invoke()
        return "break"

    def set_glyph(self, glyph):
        if self.glyph != glyph:
            self.glyph = glyph
            self.paint()

    def paint(self, _event=None):
        if not self.winfo_exists():
            return
        self.delete("vector")
        w, h = max(76, self.winfo_width()), max(76, self.winfo_height())
        cx, cy = w / 2, h / 2
        r = min(w, h) * .43
        fill = self.cget("bg")
        self.create_oval(cx-r, cy-r, cx+r, cy+r, fill=fill,
                         outline=self.border_color, width=3, tags="vector")
        color = self.glyph_color
        if self.glyph == "play":
            points = (cx-r*.30, cy-r*.48, cx-r*.30, cy+r*.48, cx+r*.48, cy)
            self.create_polygon(points, fill=color, outline=color, tags="vector")
        elif self.glyph == "pause":
            self.create_rectangle(cx-r*.34, cy-r*.45, cx-r*.08, cy+r*.45,
                                  fill=color, outline=color, tags="vector")
            self.create_rectangle(cx+r*.08, cy-r*.45, cx+r*.34, cy+r*.45,
                                  fill=color, outline=color, tags="vector")
        else:
            direction = -1 if self.glyph == "previous" else 1
            x = cx + direction*r*.16
            pts = (x+direction*r*.38, cy-r*.48, x-direction*r*.20, cy,
                   x+direction*r*.38, cy+r*.48)
            self.create_line(*pts, fill=color, width=5, capstyle="round",
                             joinstyle="round", tags="vector")
            bar_x = cx - direction*r*.35
            self.create_line(bar_x, cy-r*.45, bar_x, cy+r*.45,
                             fill=color, width=5, capstyle="round", tags="vector")
        self._painted = True


def launch(executable):
    subprocess.Popen([executable], stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                     stderr=subprocess.DEVNULL, start_new_session=True)


def quick_controls_deck(parent, font_for):
    from tv_surface import Deck

    class QuickControlsDeck(Deck):
        def __init__(self):
            super().__init__(parent, "Quick Controls", compact=True)
            self.text_slots = {}
            self.seen_text = set()

        def paint(self, event=None):
            if not self.rows or min(self.winfo_width(), self.winfo_height()) < 100:
                return
            self.seen_text.clear()
            super().paint(event)
            for slot in self.text_slots.keys() - self.seen_text:
                item, _ = self.text_slots.pop(slot)
                self.delete(item)
            self.tag_raise("overlay-text")

        def delete(self, target):
            super().delete("!overlay-text" if target == "all" else target)

        def create_text(self, *args, **kwargs):
            if "font" in kwargs:
                kwargs["font"] = font_for(kwargs["font"])
            # Keep unchanged text items across Deck repaints; painting the
            # same labels again makes Tk recompute their Xft text layout.
            slot = args + (kwargs.get("anchor"),)
            self.seen_text.add(slot)
            cached = self.text_slots.get(slot)
            if cached is None:
                item = super().create_text(*args, **kwargs, tags="overlay-text")
            else:
                item, previous = cached
                changes = {name: value for name, value in kwargs.items() if previous.get(name) != value}
                if changes:
                    self.itemconfigure(item, **changes)
            self.text_slots[slot] = item, kwargs
            return item

    return QuickControlsDeck()


class AudioControls:
    """Worker-owned PulseAudio and tone cache, shared by polling and adjustments."""
    def __init__(self):
        self.sink = None
        self.channels = []
        self.volume = self.bass = 0
        self.muted = False

    def refresh_volume(self):
        import tv_audio
        self.sink = tv_audio.volume_sink()
        volume = command(["pactl", "get-sink-volume", self.sink])
        mute = command(["pactl", "get-sink-mute", self.sink])
        if volume and volume.returncode == 0:
            self.channels = [int(value) for value in re.findall(r"/\s*(\d+)%", volume.stdout)]
            self.volume = max(self.channels, default=0)
        if mute and mute.returncode == 0:
            self.muted = "yes" in mute.stdout.lower()

    def read(self):
        import tv_audio
        self.refresh_volume()
        self.bass = tv_audio.settings()["bass"]
        return self.volume, self.muted, self.bass

    def adjust(self, operation, step):
        if operation in ("volume", "mute") and self.sink is None:
            self.refresh_volume()
        if operation == "volume":
            value = max(0, min(100, self.volume + step))
            channels = [round(value * level / self.volume) for level in self.channels] if self.volume else [value]
            result = command(["pactl", "set-sink-volume", self.sink, *(f"{level}%" for level in channels)])
            if result and result.returncode == 0:
                self.volume, self.channels = value, channels
        elif operation == "mute":
            result = command(["pactl", "set-sink-mute", self.sink, "toggle"])
            if result and result.returncode == 0:
                self.muted = not self.muted
        else:
            import tv_audio
            step = -self.bass if step is None else step
            if tv_audio.adjust("bass", step):
                self.bass = tv_audio.settings()["bass"]
                result = True
            else:
                result = None
        ok = result and (operation == "bass" or result.returncode == 0)
        return (self.volume, self.muted, self.bass), bool(ok)


class LightControls:
    def __init__(self):
        self.connected, self.mode, self.brightness = False, "unknown", 0
        self.effective_cap = 0

    def state(self):
        return self.connected, self.mode, self.brightness, self.effective_cap

    def apply(self, response):
        self.connected = bool(response.get("ok") and response.get("connected"))
        config = response.get("config") or {}
        self.mode = str(config.get("mode", "unknown"))
        try:
            self.brightness = float(config.get("max_brightness", 0))
            self.effective_cap = float(response.get("effective_cap", self.brightness))
        except (TypeError, ValueError):
            self.brightness = 0
            self.effective_cap = 0
        return self.state()

    def read(self):
        return self.apply(nanoleaf_request({"cmd": "get_status"}))

    def adjust(self, step):
        if not self.connected:
            return self.state(), "Nanoleaf controller is not connected"
        command = {"cmd": "toggle_lights"} if step is None else {"cmd": "adjust_brightness", "step": step}
        response = nanoleaf_request(command)
        if not response.get("ok"):
            return self.state(), "Could not update lights"
        return self.apply(response), ""


class MediaCard:
    def __init__(self, parent, width, accent, artwork, dismiss, passive=False):
        from tv_ui import draw_rounded_rect
        self.passive = passive
        # Both cards use the selected launcher palette; the passive card stays
        # compact and deliberately keeps its existing artwork-free layout.
        background = palette_background()
        if passive:
            parent.configure(bg=background)
        self.frame = tk.Frame(parent, bg=background, takefocus=0)
        self.frame.pack(fill="both", expand=True)
        self.surface = tk.Canvas(self.frame, bg=background, highlightthickness=0, bd=0, takefocus=0)
        self.surface.place(x=0, y=0, relwidth=1, relheight=1)
        self.surface.bind("<Configure>", lambda event: (
            self.surface.delete("surface"),
            draw_rounded_rect(self.surface, 0, 0, event.width, event.height, 18,
                              fill=background, outline=background, tags="surface")))
        body = self.body = tk.Frame(self.frame, bg=background)
        body.pack(fill="both", expand=True, padx=10, pady=8)
        self.pad = 12 if passive else 24
        header = tk.Frame(body, bg=background)
        if not passive:
            header.pack(fill="x", padx=self.pad, pady=(20, 12))
            tk.Label(header, text="NOW PLAYING", bg=background, fg=accent,
                     font=("DejaVu Sans", 11, "bold")).pack(side="left")
        if dismiss and not passive:
            tk.Button(header, text="×", command=dismiss, bg=subtle_surface(background), fg=STONE,
                      activebackground=accent,
                      activeforeground=IVORY, relief="flat", bd=0, takefocus=0,
                      font=("DejaVu Sans", 15)).pack(side="right", padx=(12, 0))
        self.clock = tk.Label(header, bg=background, fg=IVORY, font=("DejaVu Sans", 12, "bold"))
        if not passive:
            self.clock.pack(side="right")

        details = tk.Frame(body, bg=background)
        details.pack(fill="x", padx=self.pad)
        self.artwork = None
        if passive:
            tk.Label(details, text="♪", bg=subtle_surface(background), fg=accent, width=2,
                     font=("DejaVu Sans", 18, "bold")).pack(side="left", padx=(0, 9), ipady=2)
            text_column = tk.Frame(details, bg=background)
            text_column.pack(side="left", fill="x", expand=True)
        elif artwork is not None:
            from PIL import ImageTk
            self.artwork = ImageTk.PhotoImage(artwork, master=body)
            tk.Label(details, image=self.artwork, bg=background, bd=0).pack(side="left", padx=(0, 22))
        available = width - self.pad * 2 - (46 if passive else 168 if self.artwork is not None else 0)
        self.title = tk.Label(details, bg=background, fg=IVORY, anchor="w", justify="left",
                              font=("DejaVu Sans", 14 if passive else 25, "bold"),
                              wraplength=0 if passive else available, width=0)
        self.title.pack(in_=text_column if passive else details,
                        side="top" if passive else "left", fill="x", expand=not passive)
        self.artist = tk.Label(details, bg=background, fg=STONE, anchor="w",
                               font=("DejaVu Sans", 11 if passive else 17), width=0)
        if passive:
            artist_row = tk.Frame(text_column, bg=background)
            artist_row.pack(side="top", fill="x")
            self.duration = tk.Label(artist_row, bg=background, fg=STONE, font=("DejaVu Sans", 9))
            self.duration.pack(side="right", padx=(8, 0))
            self.artist.pack(in_=artist_row, side="left", fill="x", expand=True)
        else:
            self.artist.pack(fill="x")
        self.album = tk.Label(details, bg=background, fg=STONE, anchor="w",
                              font=("DejaVu Sans", 12))
        if not passive:
            self.album.pack(fill="x")
        self.details_width = available

        self.progress = tk.Canvas(body, height=2 if passive else 5,
                                  background=subtle_surface(background) if passive else BORDER_SUB,
                                  highlightthickness=0, bd=0)
        self.progress.pack(fill="x", padx=self.pad, pady=(5 if passive else 24, 4))
        self.progress_height = 2 if passive else 5
        self.bar = self.progress.create_rectangle(0, 0, 0, self.progress_height, fill=accent, width=0)
        self.fraction = 0
        self.progress.bind("<Configure>", self.paint_progress)
        footer = tk.Frame(body, bg=background)
        if not passive:
            footer.pack(fill="x", padx=self.pad)
        self.elapsed = tk.Label(footer, bg=background, fg=STONE, font=("DejaVu Sans", 11))
        if not passive:
            self.elapsed.pack(side="left")
            self.duration = tk.Label(footer, bg=background, fg=STONE, font=("DejaVu Sans", 11))
            self.duration.pack(side="right")
        self.state = tk.Label(footer, bg=background, fg=accent, font=("DejaVu Sans", 11))
        if not passive:
            self.state.pack()

    def paint_progress(self, _event=None):
        self.progress.coords(self.bar, 0, 0, self.progress.winfo_width() * self.fraction, self.progress_height)

    @staticmethod
    def set_text(widget, text):
        if widget.cget("text") != text:
            widget.configure(text=text)

    def fit(self, widget, text, available=None):
        from tkinter.font import Font
        font = Font(root=self.body, font=widget.cget("font"))
        available = self.details_width if available is None else available
        if font.measure(text) <= available:
            return text
        left, right = 0, len(text)
        while right - left > 1:
            middle = (left + right) // 2
            if font.measure(text[:middle] + "…") <= available:
                left = middle
            else:
                right = middle
        return text[:left].rstrip() + "…"

    def update_playback(self, session, elapsed):
        self.set_text(self.clock, time.strftime("%H:%M"))
        duration = session.duration if session else None
        self.set_text(self.elapsed, media_time(elapsed))
        duration_changed = duration != getattr(self, "shown_duration", object())
        self.shown_duration = duration
        if self.passive:
            self.set_text(self.duration, media_time(duration) if duration else "")
        else:
            self.set_text(self.duration, media_time(duration))
        fraction = min(1, elapsed / duration) if elapsed is not None and duration else 0
        if fraction != self.fraction:
            self.fraction = fraction
            self.paint_progress()
        details = (
            (session.title or "♪", session.artist or media_source_label(session), session.album or "",
             session.status.replace("-", " ").capitalize())
            if session else ("Nothing playing", "Start playback from any app or device", "", "Idle")
        )
        if details != getattr(self, "details", None) or duration_changed:
            self.details = details
            artist_width = self.details_width
            if self.passive and duration:
                from tkinter.font import Font
                artist_width -= Font(root=self.body, font=self.duration.cget("font")).measure(
                    media_time(duration)) + 12
            self.set_text(self.title, self.fit(self.title, details[0]))
            self.set_text(self.artist, self.fit(self.artist, details[1], max(40, artist_width)))
            self.set_text(self.album, self.fit(self.album, details[2]))
            self.set_text(self.state, details[3])


class ControlOverlay(tk.Tk):
    def __init__(self, show=True):
        super().__init__()
        self.withdraw()
        self.title(TITLE)
        self.configure(bg=BG_CANVAS)
        self.attributes("-topmost", True)
        self.bind("<Alt-F4>", lambda _event: self.close())
        self.bind("<Tab>", self.navigate_tab)
        self.bind("<ISO_Left_Tab>", self.navigate_tab)
        self.bind("<KeyPress>", self.on_key)
        self.bind("<Configure>", self.on_overlay_configure)
        self.protocol("WM_DELETE_WINDOW", self.close)

        self.target_window = 0
        self.app_kind = ""
        self.opening = False
        self.visible = False
        self.generation = 0
        self.media_mode = False
        self.keyboard_mode = False
        self.symbol_mode = False
        self.shift_mode = False
        self.focus_row = 0
        self.focus_col = 0
        self.button_rows = []
        self.highlighted = None

        self.volume = self.bass = None
        self.muted = False
        self.led_mode = "unknown"
        self.led_brightness = 0
        self.led_effective_cap = 0
        self.led_connected = False
        self.control_index = 0
        self.closing = False
        self.cpu_snapshot = None
        self.audio = AudioControls()
        self.lights = LightControls()
        self.bluez = BlueZ()
        self.playback = None
        self.position_sample = (None, time.monotonic())
        self.toast = None
        self.toast_timer = None
        self.launcher_focus = False
        self.launcher_focus_pending = False
        self.launcher_status = None
        self.status_pending = False
        self.status_next_poll = 0.0
        self.launcher_status_state = ("", False, False)
        try:
            from tv_launcher_status import LauncherStatus, read_status
            self.status_reader = read_status
            self.launcher_status = LauncherStatus(
                self, shape=set_passive_window_shape, background=palette_background()
            )
            self.launcher_status.place_for_display(self.winfo_screenwidth(), self.winfo_screenheight())
        except (ImportError, OSError, AttributeError, TypeError, tk.TclError):
            self.status_reader = None
        self.device_active = ""
        self.media_notice = ""
        self.media_command_pending = False
        self.accent, self.wallpaper = ACCENT, None
        self.jobs = {}
        self.results = queue.SimpleQueue()
        self.completions = {}
        self.pending_jobs = 0
        self.result_timer = None
        self.render_timer = None
        self.shape_timer = None
        self.shape_size = None
        self.refreshing_controls = False
        self.refreshing_media = False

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
        self.deck = None
        self.keyboard = tk.Frame(self.content, bg=BG_CANVAS)
        self.keyboard_widgets = []
        self.keyboard_frames = []
        self.media_card = None
        self.fonts = {}

        self.refresh_controls()
        self.poll_status()
        self.poll_media()
        self.submit("theme", media_theme, self.apply_theme)
        self.after(500, self.tick)
        # Start focus detection alongside the initial status/media probes;
        # delaying this made both launcher indicators appear late at startup.
        self.refresh_launcher_card()
        self.after(200, self.prewarm_keyboard)
        if show:
            self.open()

    def submit(self, lane, work, done=None):
        if lane not in self.jobs:
            self.jobs[lane] = ThreadPoolExecutor(max_workers=1, thread_name_prefix=f"tv-{lane}")
        future = self.jobs[lane].submit(work)
        self.completions[future] = done
        results = self.results
        future.add_done_callback(results.put)
        self.pending_jobs += 1
        if self.result_timer is None:
            self.result_timer = self.after(12, self.finish_jobs)

    def finish_jobs(self):
        self.result_timer = None
        while True:
            try:
                future = self.results.get_nowait()
            except queue.Empty:
                break
            self.pending_jobs -= 1
            done = self.completions.pop(future)
            try:
                value = future.result()
            except Exception:
                log_event(traceback.format_exc())
                value = None
            if done:
                done(value)
        if self.pending_jobs and self.result_timer is None:
            self.result_timer = self.after(12 if self.visible or self.opening else 48, self.finish_jobs)

    def toggle(self):
        if self.visible or self.opening:
            self.close()
        else:
            self.open(media=self.toast is not None)

    def open(self, media=False):
        self.dismiss_toast()
        if self.launcher_status is not None:
            self.launcher_status.set_visible(False)
        self.generation += 1
        generation = self.generation
        self.opening = True
        self.target_window = 0
        self.app_kind = ""
        self.control_index = 0
        try:
            import tv_wallpaper
            self.accent = tv_wallpaper.accent()
        except (ImportError, AttributeError, OSError, ValueError):
            pass
        self.refresh_button_theme()
        self.show_controls()
        if media:
            self.show_media()
        self.refresh_controls()
        def display(target):
            if generation != self.generation:
                return
            if target:
                self.target_window, self.app_kind = target
            if self.opening:
                self.opening = False
                self.visible = True
                self.raise_overlay()

        self.submit("window", lambda: (active_window(), read_app_state()[0]), display)
        display(None)

    def raise_overlay(self):
        if not self.visible:
            return
        self.deiconify()
        self.lift()
        self.focus_force()
        self.update_idletasks()
        self.apply_interactive_shape()
        self.focus_selected()

    def on_overlay_configure(self, _event=None):
        if self.visible and self.shape_timer is None:
            self.shape_timer = self.after_idle(self.apply_interactive_shape)

    def apply_interactive_shape(self):
        self.shape_timer = None
        if not (self.visible or self.opening):
            return
        width, height = self.winfo_width(), self.winfo_height()
        if width < 100 or height < 100 or self.shape_size == (width, height):
            return
        if set_passive_window_shape(
                self.winfo_id(), rounded_rectangles(width, height, 24), empty_input=False):
            self.shape_size = (width, height)

    def focus_selected(self):
        if not self.button_rows:
            return
        self.focus_row = max(0, min(self.focus_row, len(self.button_rows) - 1))
        row = self.button_rows[self.focus_row]
        self.focus_col = max(0, min(self.focus_col, len(row) - 1))
        selected = row[self.focus_col]
        surface, focus_fill, selected_fill = button_palette()
        if selected is not self.highlighted:
            if self.highlighted is not None:
                self.highlighted.configure(bg=surface, fg=IVORY,
                                           highlightbackground=self.accent, relief="flat")
            selected.configure(bg=selected_fill, fg=BG_CANVAS,
                               highlightbackground=focus_fill, relief="solid")
            self.highlighted = selected
        selected.focus_set()

    def set_button_rows(self, rows):
        self.button_rows = rows
        self.focus_row = min(self.focus_row, len(rows) - 1) if rows else 0
        if rows:
            self.focus_col = min(self.focus_col, len(rows[self.focus_row]) - 1)
        self.focus_selected()

    def make_button(self, parent, label, action, row, col, font_size=17):
        surface, focus_fill, _selected_fill = button_palette()
        button = tk.Button(
            parent,
            text=label,
            command=action,
            font=self.font_for(("DejaVu Sans", font_size, "bold")),
            bg=surface,
            fg=IVORY,
            activebackground=focus_fill,
            activeforeground=BG_CANVAS,
            highlightthickness=2,
            highlightbackground=self.accent,
            highlightcolor=focus_fill,
            bd=0,
            relief="flat",
            wraplength=max(90, int(self.screen_width / 10)),
            takefocus=0,
        )
        button.bind("<Button-1>", lambda _event, r=row, c=col: self.set_focus(r, c))
        # Handle remote keys before Tk's Button bindings (notably Space).
        button.bindtags((str(self), str(button), "Button", "all"))
        return button

    def font_for(self, spec):
        if spec not in self.fonts:
            from tkinter.font import Font
            family, size, weight = spec
            self.fonts[spec] = Font(root=self, family=family, size=size, weight=weight)
        return self.fonts[spec]

    def navigate_tab(self, event):
        step = -1 if event.state & 1 or event.keysym == "ISO_Left_Tab" else 1
        if self.keyboard_mode or self.media_mode:
            keys = [(row, col) for row, buttons in enumerate(self.button_rows) for col in range(len(buttons))]
            self.set_focus(*keys[(keys.index((self.focus_row, self.focus_col)) + step) % len(keys)])
        else:
            self.move_focus("Up" if step < 0 else "Down")
        return "break"

    def set_focus(self, row, col):
        self.focus_row, self.focus_col = row, col
        self.focus_selected()

    def clear_content(self):
        if self.deck is not None:
            self.deck.pack_forget()
        self.keyboard.pack_forget()
        if self.media_card is not None:
            self.media_card.frame.destroy()
            self.media_card = None
        if self.highlighted is not None and self.highlighted.winfo_exists():
            self.highlighted.configure(bg=button_palette()[0], fg=IVORY,
                                       highlightbackground=self.accent, relief="flat")
        self.button_rows = []
        self.highlighted = None

    def resize_panel(self, height):
        margin = round(self.screen_width * .035)
        height = min(height, self.screen_height - margin)
        self.geometry(f"{self.screen_width-margin*2}x{height}+{margin}+{self.screen_height-height-margin//2}")

    def set_status(self, text):
        self.message.set(text)
        self.update_control_labels()

    def show_controls(self):
        self.keyboard_mode = False
        self.media_mode = False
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
        if self.deck is None:
            self.deck = quick_controls_deck(self.content, self.font_for)
        else:
            self.deck.pack(fill="both", expand=True)
        if self.visible:
            self.focus_set()
        self.actions = [
            (lambda d: self.change_audio("volume", d*5), lambda: self.change_audio("mute")),
            (lambda d: self.change_audio("bass", d), lambda: self.change_audio("bass")),
            (lambda d: self.change_lights(d*5), self.change_lights),
            (lambda d: self.zoom("ctrl+plus" if d>0 else "ctrl+minus"), lambda: self.zoom("ctrl+0")),
            (None, self.show_keyboard), (None, self.open_audio_settings),
            (None, self.hide_app), (None, self.restart_app), (None, self.show_media), (None, self.close)]
        self.update_control_labels()

    def open_audio_settings(self):
        self.close(restore_app=False)
        self.submit("launch", lambda: launch("/usr/local/bin/tv-av-settings"))

    def apply_theme(self, theme):
        if theme:
            self.accent, self.wallpaper = theme
            if self.launcher_status is not None:
                self.launcher_status.set_background(palette_background())
                self.launcher_status.update(*self.launcher_status_state, self.accent)
            if self.toast is not None:
                self.toast.configure(bg=palette_background())
            self.refresh_button_theme()

    def refresh_button_theme(self):
        surface, focus_fill, selected_fill = button_palette()
        for row in self.button_rows:
            for button in row:
                try:
                    button.configure(bg=surface, activebackground=focus_fill,
                                     highlightbackground=focus_fill)
                except tk.TclError:
                    pass
        if self.highlighted is not None:
            try:
                self.highlighted.configure(bg=selected_fill, fg=BG_CANVAS,
                                           highlightbackground=focus_fill, relief="solid")
            except tk.TclError:
                pass

    def refresh_launcher_card(self, schedule=True):
        if schedule:
            self.toast_timer = None
        eligible = bool(self.playback and self.playback.active and not (self.visible or self.opening))
        if (schedule and (self.launcher_status is not None or eligible)
                and not self.launcher_focus_pending):
            self.probe_launcher_focus()
        if self.launcher_status is not None:
            foreground = bool(self.launcher_focus and not (self.visible or self.opening))
            self.launcher_status.set_visible(foreground)
            if (foreground and not self.status_pending
                    and time.monotonic() >= self.status_next_poll):
                self.status_pending = True
                self.status_next_poll = time.monotonic() + 2.5
                self.submit("launcher-status", self.status_reader, self.receive_launcher_status)
        if eligible and self.launcher_focus:
            if self.toast is None:
                self.toast = tk.Toplevel(self, takefocus=0)
                self.toast.withdraw()
                self.toast.title("Now Playing")
                self.toast.overrideredirect(True)
                self.toast.attributes("-topmost", True)
                self.toast.attributes("-alpha", 0.0)
                width = min(400, round(self.screen_width * .32))
                card = MediaCard(self.toast, width, self.accent, None, None, passive=True)
                card.update_playback(self.playback, self.elapsed())
                margin = round(self.screen_height * .035)
                self.toast.update_idletasks()
                height = card.frame.winfo_reqheight()
                self.toast.geometry(f"{width}x{height}+{(self.screen_width-width)//2}+{margin}")
                self.toast.update_idletasks()
                self.toast.deiconify()
                self.toast.update_idletasks()
                if not set_rounded_passive_shape(self.toast.winfo_id(), width, height):
                    self.toast.destroy()
                    self.toast = None
                    if schedule and self.toast_timer is None:
                        self.toast_timer = self.after(250, self.refresh_launcher_card)
                    return
                self.toast.attributes("-alpha", 1.0)
                self.toast_card = card
            else:
                self.toast_card.update_playback(self.playback, self.elapsed())
        else:
            self.dismiss_toast()
        # Track focus independently of the slower media metadata polling so
        # the passive widget disappears promptly when another app is opened.
        if schedule and self.toast_timer is None:
            self.toast_timer = self.after(250, self.refresh_launcher_card)

    def receive_launcher_focus(self, active):
        self.launcher_focus_pending = False
        self.launcher_focus = bool(active)
        if not self.launcher_focus and self.launcher_status is not None:
            self.launcher_status.set_visible(False)
        self.refresh_launcher_card(schedule=False)

    def receive_launcher_status(self, state):
        self.status_pending = False
        if state and self.launcher_status is not None:
            self.launcher_status_state = state
            self.launcher_status.update(*state, self.accent)

    def probe_launcher_focus(self):
        """Asynchronously report Flex focus for status/card clients."""
        if self.launcher_focus_pending:
            return
        self.launcher_focus_pending = True
        self.submit("focus", launcher_is_active, self.receive_launcher_focus)

    def dismiss_toast(self):
        if self.toast is not None:
            self.toast.destroy()
            self.toast = None

    def make_media_card(self, parent, width, dismiss=None):
        card = MediaCard(parent, width, self.accent, self.wallpaper, dismiss)
        card.update_playback(self.playback, self.elapsed())
        return card

    def show_media(self):
        self.dismiss_toast()
        self.clear_content()
        self.keyboard_mode, self.media_mode = False, True
        self.media_notice = ""
        self.status.pack_forget()
        self.footer.pack_forget()
        self.page_title.pack_forget()
        self.content.pack_forget()
        self.content.pack(fill="both", expand=True)
        width = min(760, round(self.screen_width * .76))
        height = min(500, round(self.screen_height * .48))
        margin = round(self.screen_width * .035)
        self.geometry(f"{width}x{height}+{self.screen_width-width-margin}+{self.screen_height-height-margin}")
        self.media_card = card = self.make_media_card(self.content, width)
        actions = tk.Frame(card.body, bg=palette_background())
        actions.pack(fill="x", padx=card.pad, pady=(10, 5))
        buttons = []
        transport = (
            ("Previous", "previous", lambda: self.media_action("Previous")),
            ("Play", "play", lambda: self.media_action("Pause" if self.playback and self.playback.active else "Play")),
            ("Next", "next", lambda: self.media_action("Next")),
        )
        for col, (label, glyph, action) in enumerate(transport):
            actions.grid_columnconfigure(col, weight=1, uniform="media")
            button = TransportButton(actions, label, action, glyph, bg=palette_background(),
                                     fg=IVORY, highlightbackground=button_palette()[0])
            button.grid(row=0, column=col, padx=14, pady=4)
            buttons.append(button)
        controls = self.make_button(actions, "Controls", self.show_controls, 0, 3, font_size=13)
        controls.grid(row=0, column=3, sticky="ew", padx=(18, 3), ipady=8)
        buttons.append(controls)
        self.media_hint = tk.Label(card.body, bg=palette_background(), fg=STONE, font=("DejaVu Sans", 11), anchor="w")
        self.media_hint.pack(fill="x", padx=card.pad, pady=(4, 8))
        self.focus_row, self.focus_col = 0, 1
        self.set_button_rows([buttons])
        self.update_media_view()
        self.refresh_media()

    def elapsed(self):
        position, observed = self.position_sample
        if position is None or not self.playback:
            return None
        if self.playback.active:
            position += round((time.monotonic() - observed) * 1000)
        return min(position, self.playback.duration) if self.playback.duration else position

    def update_media_view(self):
        elapsed = self.elapsed()
        if self.toast is not None:
            self.toast_card.update_playback(self.playback, elapsed)
        if self.media_mode and (self.visible or self.opening):
            self.media_card.update_playback(self.playback, elapsed)
            active = self.playback and self.playback.active
            self.button_rows[0][1].set_glyph("pause" if active else "play")
            MediaCard.set_text(
                self.media_hint,
                self.media_notice or "Previous   •   Play / Pause   •   Next   •   Controls     ← → Navigate   OK Select   Back Close",
            )

    def refresh_media(self):
        if not self.refreshing_media:
            self.refreshing_media = True
            preferred = self.playback.device if self.playback else ""
            bluez = self.bluez
            self.submit("bluez", lambda: bluez.playback(preferred), self.receive_playback)

    def poll_media(self):
        self.refresh_media()
        if self.playback and self.playback.active:
            interval = 400
        elif self.launcher_status is not None and self.launcher_focus:
            interval = 550
        else:
            interval = 1500
        self.after(interval, self.poll_media)

    def receive_playback(self, result):
        self.refreshing_media = False
        if result is None:
            return
        available, session = result
        # A transient timeout shouldn't re-announce the same playback on the next poll.
        if not available:
            self.media_failures = getattr(self, "media_failures", 0) + 1
            if self.media_failures < 3:
                return
        else:
            self.media_failures = 0
        previous = self.playback
        self.playback = session
        if (previous != session or self.position_sample[0] is None):
            self.position_sample = (session.position if session else None, time.monotonic())
        device_active = session.device if session and session.active else ""
        if not device_active:
            pass
        elif device_active != self.device_active and not (self.visible or self.opening):
            self.submit("theme", media_theme, self.apply_theme)
        self.device_active = device_active
        self.update_media_view()
        self.update_control_labels()
        self.refresh_launcher_card(schedule=False)

    def media_action(self, action):
        session = self.playback
        if not session or not (session.player or session.controller):
            self.media_notice = "Playback controls unavailable · use the connected device"
            self.update_media_view()
            return
        if self.media_command_pending:
            return
        self.media_command_pending = True

        def finish(ok):
            self.media_command_pending = False
            self.media_notice = "" if ok else "The connected device did not accept the command"
            self.update_media_view()
            self.refresh_media()

        bluez = self.bluez
        self.submit("bluez", lambda: bluez.action(session, action), finish)

    def tick(self):
        self.update_media_view()
        if self.visible and getattr(self, "control_clock", None) != time.strftime("%H:%M"):
            self.update_control_labels()
        self.after(500, self.tick)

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
        if not self.keyboard_mode:
            self.clear_content()
            self.resize_panel(round(self.screen_height * .63))
            self.content.pack_forget()
            self.page_title.pack(fill="x", padx=24, pady=(18, 12))
            self.footer.pack(side="bottom", fill="x", padx=24, pady=(0, 14))
            self.status.pack(side="bottom", fill="x", padx=24, pady=(4, 9))
            self.content.pack(fill="both", expand=True, padx=20)
            self.keyboard.pack(fill="both", expand=True)
            self.footer.configure(text="GREEN  Close overlay     •     BACK  Return to controls     •     ◀ ▶ ▲ ▼  Navigate     •     OK  Type")
        self.keyboard_mode = True
        self.media_mode = False
        if reset_layout:
            self.symbol_mode = False
            self.shift_mode = False
            self.focus_row, self.focus_col = 0, 0
        while len(self.keyboard_widgets) < len(self.KEYBOARD_SIZES):
            self.prepare_keyboard_row()
        self.key_values = self.keyboard_rows()
        rows = []
        for entries, row_frame, buttons in zip(self.key_values, self.keyboard_frames, self.keyboard_widgets):
            previous_size = sum(bool(button.winfo_manager()) for button in buttons)
            for col, (label, _) in enumerate(entries):
                button = buttons[col]
                if button.cget("text") != label:
                    button.configure(text=label)
                if col >= previous_size:
                    row_frame.grid_columnconfigure(col, weight=1, uniform="keyboard")
                    button.grid(row=0, column=col, sticky="nsew", padx=4, pady=5)
            for col in range(len(entries), previous_size):
                buttons[col].grid_remove()
                row_frame.grid_columnconfigure(col, weight=0, uniform="")
            rows.append(buttons[:len(entries)])
        self.set_button_rows(rows)
        if reset_layout:
            self.set_status("Keys go to the text field that was active in the app")

    KEYBOARD_SIZES = (10, 10, 9, 10, 8, 4)

    def prewarm_keyboard(self):
        if len(self.keyboard_widgets) < len(self.KEYBOARD_SIZES):
            self.prepare_keyboard_row()
            self.after(20, self.prewarm_keyboard)

    def prepare_keyboard_row(self):
        row_idx = len(self.keyboard_widgets)
        self.keyboard.grid_columnconfigure(0, weight=1)
        row_frame = tk.Frame(self.keyboard, bg=BG_CANVAS)
        self.keyboard_frames.append(row_frame)
        self.keyboard.grid_rowconfigure(row_idx, weight=1, uniform="keyboard")
        row_frame.grid(row=row_idx, column=0, sticky="nsew")
        row_frame.grid_propagate(False)
        row_frame.grid_rowconfigure(0, weight=1)
        row_buttons = []
        for col_idx in range(self.KEYBOARD_SIZES[row_idx]):
            small = (row_idx, col_idx) in ((4, 7), (5, 3))
            button = self.make_button(
                row_frame,
                "",
                lambda row=row_idx, col=col_idx: self.press_keyboard_key(self.key_values[row][col][1]),
                row_idx,
                col_idx,
                font_size=(14 if small else 18) if self.screen_height >= 900 else (12 if small else 15),
            )
            row_buttons.append(button)
        self.keyboard_widgets.append(row_buttons)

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
            if not (self.keyboard_mode or self.media_mode):
                self.actions[self.control_index][1]()
            elif self.button_rows:
                try:
                    self.button_rows[self.focus_row][self.focus_col].invoke()
                except (IndexError, tk.TclError):
                    pass
            return "break"
        if self.media_mode:
            media_keys = {"space": "Pause" if self.playback and self.playback.active else "Play",
                          "Prior": "Previous", "Next": "Next"}
            if key in media_keys:
                self.media_action(media_keys[key])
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
        if not (self.keyboard_mode or self.media_mode):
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
        if self.media_mode:
            self.set_focus(0, (self.focus_col + (1 if direction in ("Right", "Down") else -1))
                           % len(self.button_rows[0]))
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
        target, generation = self.target_window, self.generation

        def send():
            active = command(["xdotool", "windowactivate", "--sync", str(target)], timeout=1)
            if not active or active.returncode != 0:
                return "Could not focus the app window"
            result = command(["xdotool", "key", "--clearmodifiers", xkey], timeout=1)
            return "" if result and result.returncode == 0 else f"Could not send key: {key}"

        def finish(error):
            if generation == self.generation and self.visible:
                if error:
                    self.set_status(error)
                self.raise_overlay()

        self.submit("window", send, finish)

    def apply_audio(self, state):
        if state is not None:
            self.volume, self.muted, self.bass = state
            self.update_control_labels()

    def apply_lights(self, state):
        if state is not None:
            self.led_connected, self.led_mode, self.led_brightness, self.led_effective_cap = state
            self.update_control_labels()

    def refresh_controls(self):
        if self.refreshing_controls:
            return
        self.refreshing_controls = True
        pending = 3

        def finish(callback, result):
            nonlocal pending
            callback(result)
            pending -= 1
            if not pending:
                self.refreshing_controls = False

        previous = self.cpu_snapshot

        def stats():
            current = read_cpu_counters()
            return current, format_resource_stats(calculate_cpu_percent(previous, current),
                                                  read_memory_usage(), read_soc_temperature())

        def apply_stats(result):
            if result is not None:
                self.cpu_snapshot, self.stats = result
                self.update_control_labels()

        self.submit("audio", self.audio.read, lambda state: finish(self.apply_audio, state))
        self.submit("lights", self.lights.read, lambda state: finish(self.apply_lights, state))
        self.submit("stats", stats, lambda state: finish(apply_stats, state))

    def poll_status(self):
        if self.visible:
            self.refresh_controls()
        self.after(4000, self.poll_status)

    def update_control_labels(self):
        if (self.keyboard_mode or self.media_mode or self.closing
                or not (self.visible or self.opening) or self.render_timer is not None):
            return
        self.render_timer = self.after_idle(self.render_controls)

    def render_controls(self):
        self.render_timer = None
        if self.keyboard_mode or self.media_mode or not (self.visible or self.opening):
            return
        volume = "—" if self.volume is None else f"{self.volume}%"
        bass = "—" if self.bass is None else f"{self.bass:+d} dB"
        lights = f"{self.led_brightness:g}%"
        if self.led_mode == "off":
            lights = f"Off · {lights}"
        elif self.led_effective_cap < self.led_brightness:
            lights += f" · {self.led_effective_cap:g}% cap"
        rows = [
            ("◖  Volume", "Muted" if self.muted else volume, None if self.volume is None else self.volume/100),
            ("♪  Bass", bass, None if self.bass is None else tv_audio.tone_fraction("bass", self.bass)),
            ("✦  Lights", lights, self.led_brightness/100)
            if self.led_connected else ("✦  Lights", "Offline"),
            ("↗  Zoom", "−    /    +"), ("⌨  Keyboard", "›"), ("⚙  Sound settings", "›"),
            ("◧  Hide app", "›"), ("↻  Restart app", "›"),
            ("▶  Now Playing", "Playing" if self.playback and self.playback.active else "›"), ("×  Done", "")]
        hints = ["OK   Mute", "OK   Reset", "OK   Toggle", "OK   Reset"]
        hint = "← →  Adjust      •      " + hints[self.control_index] if self.control_index < 4 else "OK   Select"
        self.control_clock = time.strftime("%H:%M")
        view = (rows, self.control_index, self.control_clock, self.stats, hint, self.message.get())
        if view != getattr(self.deck, "last_view", None):
            self.deck.last_view = view
            self.deck.show(*view)

    def change_audio(self, operation, step=None):
        generation = self.generation

        def finish(result):
            if result is not None:
                state, ok = result
                self.apply_audio(state)
            else:
                ok = False
            if generation == self.generation and self.visible and not (self.keyboard_mode or self.media_mode):
                error = "Sound filter offline · restart TV session" if operation == "bass" else "Sound control unavailable"
                self.set_status("" if ok else error)

        audio = self.audio
        self.submit("audio", lambda: audio.adjust(operation, step), finish)

    def change_lights(self, step=None):
        generation = self.generation

        def finish(result):
            state, message = result or (None, "Could not update lights")
            self.apply_lights(state)
            if generation == self.generation and self.visible and not (self.keyboard_mode or self.media_mode):
                self.set_status(message)

        lights = self.lights
        self.submit("lights", lambda: lights.adjust(step), finish)

    def zoom(self, key):
        self.send_key_to_app(key)

    def hide_app(self):
        if not self.app_kind:
            self.close()
            return
        target, generation = self.target_window, self.generation

        def hide():
            if target:
                result = command(["xdotool", "windowminimize", str(target)])
                if result is None or result.returncode != 0:
                    return False
            return True

        def finish(ok):
            if generation != self.generation:
                return
            if not ok:
                self.set_status("Could not hide the app window")
                return
            self.close(restore_app=False)
            self.submit("window", activate_flex)

        self.submit("window", hide, finish)

    def restart_app(self):
        if not self.target_window:
            self.set_status("No tracked media app to restart")
            return
        if getattr(self, "restarting", False):
            return
        self.restarting = True
        target, generation = self.target_window, self.generation
        self.set_status("Closing app cleanly before restart…")

        def begin():
            kind, pid = read_app_state()
            if kind not in ("fladder", "youtube", "limusic", "vlc") or pid <= 0:
                return None
            result = command(["wmctrl", "-ic", hex(target)])
            return (kind, pid) if result and result.returncode == 0 else None

        def finish(state):
            if not state:
                self.restarting = False
                if generation == self.generation:
                    self.set_status("Could not close the tracked media app")
                return
            self.wait_for_app_exit(*state, time.monotonic() + 10, generation)

        self.submit("window", begin, finish)

    def wait_for_app_exit(self, kind, pid, deadline, generation):
        try:
            os.kill(pid, 0)
            still_running = read_app_state() == (kind, pid)
        except OSError:
            still_running = False
        if still_running and time.monotonic() < deadline:
            self.after(200, lambda: self.wait_for_app_exit(kind, pid, deadline, generation))
            return
        if still_running:
            self.restarting = False
            if generation == self.generation:
                self.set_status("App did not close; restart was cancelled")
            return

        def restart():
            launch(f"/usr/local/bin/launch-{kind}")
            return True

        def finish(ok):
            self.restarting = False
            if generation == self.generation:
                if ok:
                    self.close(restore_app=False)
                else:
                    self.set_status("Could not restart app")

        self.submit("launch", restart, finish)

    def on_close_signal(self, _sig, _frame):
        self.after_idle(self.destroy)

    def close(self, restore_app=True):
        if not (self.visible or self.opening):
            return
        self.generation += 1
        self.visible = self.opening = False
        self.keyboard_mode = self.media_mode = False
        self.withdraw()
        if restore_app and self.target_window:
            target = self.target_window
            self.submit("window", lambda: command(["wmctrl", "-ia", hex(target)]))

    def destroy(self):
        if self.closing:
            return
        self.closing = True
        for callback in self.tk.splitlist(self.tk.call("after", "info")):
            self.after_cancel(callback)
        for worker in self.jobs.values():
            worker.shutdown(wait=False, cancel_futures=True)
        self.completions.clear()
        super().destroy()


def activate_flex():
    result = command(["wmctrl", "-l"])
    if result and result.returncode == 0:
        for line in result.stdout.splitlines():
            if "flex" in line.lower():
                command(["wmctrl", "-ia", line.split()[0]])
                break


def run_overlay(show):
    with OVERLAY_LOCK.open("a") as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            if show:
                for _ in range(10):
                    if request_overlay(b"toggle"):
                        break
                    time.sleep(.02)
            return

        app = None
        stop_requested = False

        def terminate(sig, frame):
            nonlocal stop_requested
            stop_requested = True
            if app is not None:
                app.on_close_signal(sig, frame)

        signal.signal(signal.SIGTERM, terminate)
        with socket.socket(socket.AF_UNIX, socket.SOCK_DGRAM) as receiver:
            OVERLAY_SOCKET.unlink(missing_ok=True)
            receiver.bind(str(OVERLAY_SOCKET))
            OVERLAY_SOCKET.chmod(0o600)
            receiver.setblocking(False)
            try:
                app = ControlOverlay(show=show)
                if stop_requested:
                    app.destroy()
                    return

                def receive_request(server, _mask):
                    request = server.recv(32)
                    if request == b"toggle":
                        app.toggle()
                    elif request == b"stop":
                        app.destroy()

                app.createfilehandler(receiver, tk.READABLE, receive_request)
                try:
                    app.mainloop()
                finally:
                    app.deletefilehandler(receiver)
            finally:
                OVERLAY_SOCKET.unlink(missing_ok=True)


if __name__ == "__main__":
    try:
        run_overlay(show="--daemon" not in sys.argv)
    except Exception:
        log_event(traceback.format_exc())
        raise
PYEOF
chmod +x /usr/local/bin/tv-overlay.py
