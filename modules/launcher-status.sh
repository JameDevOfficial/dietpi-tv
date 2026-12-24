# Install the non-interactive Flex launcher status overlay.
cat > /usr/local/lib/tv_launcher_status.py <<'PYEOF'
"""Small click-through status row for the Flex launcher clock area.

The owner supplies state and visibility; this module deliberately starts no
poller and does not decide when Flex is foregrounded.
"""
import json
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
import io
import subprocess
import tkinter as tk
from PIL import Image, ImageTk


def _command(args, timeout=0.25):
    try:
        result = subprocess.run(args, check=True, capture_output=True, text=True,
                                timeout=timeout)
        return result.stdout.strip()
    except (OSError, subprocess.SubprocessError):
        return ""


def _network():
    # Ordered default routes: prefer the first IPv4 route, then IPv6 fallback.
    routes = []
    for family in ("-4", "-6"):
        raw = _command(["ip", family, "-j", "route", "show", "default"])
        try:
            routes.extend(json.loads(raw))
        except (ValueError, TypeError):
            continue
        if routes:
            break
    for route in sorted(routes, key=lambda item: item.get("metric", 0)):
        dev = route.get("dev")
        if not dev:
            continue
        base = Path("/sys/class/net") / dev
        if (base / "wireless").exists() or (base / "phy80211").exists():
            return "wifi"
        # A default route on a non-wireless interface is the wired connection.
        if base.exists():
            return "ethernet"
    return None


def _bluetooth_connected():
    try:
        import dbus
        objects = dbus.SystemBus().call_blocking(
            "org.bluez", "/",
            "org.freedesktop.DBus.ObjectManager", "GetManagedObjects",
            "", [], timeout=1.0,
        )
        return any(
            bool(interfaces["org.bluez.Device1"].get("Connected", False))
            for interfaces in objects.values()
            if "org.bluez.Device1" in interfaces
        )
    except Exception:
        # BlueZ, its system bus, or python3-dbus may be unavailable.
        pass
    return False


def _audio_state():
    """Return (muted, percent) from one query of the routed physical sink."""
    try:
        import tv_audio
        sink = tv_audio.volume_sink()
        output = _command(["pactl", "-f", "json", "list", "sinks"], timeout=0.8)
        sinks = json.loads(output)
        if not isinstance(sinks, list):
            return None
        if not sink or sink == "@DEFAULT_SINK@":
            sink = _command(["pactl", "get-default-sink"], timeout=0.3)
        target = next((item for item in sinks if item.get("name") == sink), None)
        if not target:
            return None
        channels = target.get("volume", {})
        values = [v.get("value_percent") for v in channels.values()
                  if isinstance(v, dict) and v.get("value_percent") is not None]
        if not values:
            return None
        percentages = []
        for value in values:
            try:
                percentages.append(float(str(value).rstrip("%")))
            except (TypeError, ValueError):
                continue
        if not percentages:
            return None
        return bool(target.get("mute", False)), round(sum(percentages) / len(percentages))
    except (ImportError, OSError, subprocess.SubprocessError, AttributeError):
        return None
    except (ValueError, TypeError):
        return None


_ICON_PATHS = {
    ("network", "ethernet"): "status/24/network-wired.svg",
    ("network", "wifi"): "status/24/network-wireless-100.svg",
    ("bluetooth", ""): "preferences/24/preferences-system-bluetooth-activated-symbolic.svg",
    ("audio", "muted"): "status/24/audio-volume-muted.svg",
    ("audio", "zero"): "status/24/audio-volume-muted.svg",
    ("audio", "sound-1"): "status/24/audio-volume-low.svg",
    ("audio", "sound-2"): "status/24/audio-volume-medium.svg",
    ("audio", "sound-3"): "status/24/audio-volume-high.svg",
}


def _icon_image(kind, state, size):
    """Load a Breeze SVG as a white, alpha-masked Tk image."""
    relative = _ICON_PATHS[(kind, state)]
    path = Path("/usr/share/icons/breeze") / relative
    result = subprocess.run(
        ["rsvg-convert", "-w", str(size), "-h", str(size), str(path)],
        check=True, capture_output=True, timeout=2,
    )
    alpha = Image.open(io.BytesIO(result.stdout)).convert("RGBA").getchannel("A")
    image = Image.new("RGBA", alpha.size, "#ffffff")
    image.putalpha(alpha)
    return image, alpha


def read_status():
    """Return (network, bluetooth_connected, (muted, percent)); audio may be unavailable."""
    # Independent probes must not add their timeouts together on first display.
    with ThreadPoolExecutor(max_workers=3) as pool:
        network = pool.submit(_network)
        bluetooth = pool.submit(_bluetooth_connected)
        audio = pool.submit(_audio_state)
        return network.result(), bluetooth.result(), audio.result()


class LauncherStatus:
    """Draw network, connected Bluetooth, and audio state in a Tk child window.

    parent is the owner's Tk root. x/y are screen coordinates and should be
    chosen from the measured Flex clock bounds on the target display.
    """

    def __init__(self, parent, x=0, y=0, size=30, gap=8,
                 background="#000000", shape=None):
        self.parent = parent
        self.size = size
        self.gap = gap
        self.shape = shape
        self._states = ("", False, None, "#ffffff")
        self._drawn = None
        self._ready = False
        self._ready_size = None
        self._visible_width = 12
        self._display = None
        self._shown = False
        self._icon_cache = {}
        self._icon_masks = []
        self._x, self._y = int(x), int(y)
        self.window = tk.Toplevel(parent)
        self.window.withdraw()
        self.window.overrideredirect(True)
        self.window.attributes("-topmost", True)
        self.window.attributes("-alpha", 0.0)
        self.window.title("Launcher Status")
        self.window.configure(takefocus=0)
        self.window.configure(bg="#ffffff")
        self.canvas = tk.Canvas(
            self.window, bg="#ffffff", highlightthickness=0, bd=0,
            width=size * 3 + gap * 2, height=size + 4,
        )
        self.canvas.pack()
        self.move(x, y)
        self.window.update_idletasks()
        self._draw()

    def place_for_display(self, width, height, font_size=54, margin=0.10,
                          below_clock=10):
        """Place row below clock/date, right-aligned to the clock's inset."""
        inset = round(height * margin)
        self._display = (width, height, font_size, margin, below_clock)
        # The clock/date's right edge is inset by the same amount; keep this
        # row's rightmost ink on that edge rather than allowing a padded pill.
        self.move(width - inset - self._visible_width,
                  inset + 2 * font_size + below_clock)

    def move(self, x, y):
        self._x, self._y = int(x), int(y)
        self.window.geometry(f"+{self._x}+{self._y}")

    def set_background(self, color):
        """Retain the legacy API; the shape-clipped status surface is white."""
        pass

    def update(self, network, bluetooth, muted, accent):
        """Update state. network is 'ethernet', 'wifi', or false/None."""
        self._states = (network, bool(bluetooth), muted, accent)
        if self._states != self._drawn:
            self._ready = False
            self._draw()

    def _draw(self):
        network, bluetooth, muted, color = self._states
        c, s = self.canvas, self.size
        c.delete("all")
        self._icon_masks = []
        icons = []
        if network in ("ethernet", "wifi"):
            icons.append(("network", network))
        if bluetooth:
            icons.append(("bluetooth", ""))
        audio_state = self._normalize_audio(muted)
        if audio_state is not None:
            is_muted, percent = audio_state
            icons.append(("audio", "muted" if is_muted else
                          "zero" if percent <= 0 else
                          "sound-" + str(min(3, max(1, (percent + 32) // 33)))))
        row_width = len(icons) * s + max(0, len(icons) - 1) * self.gap
        self._visible_width = row_width
        if self._display:
            width, height, font_size, margin, below_clock = self._display
            inset = round(height * margin)
            self.move(width - inset - row_width,
                      inset + 2 * font_size + below_clock)
        self.canvas.configure(width=max(1, row_width), height=s + 4)
        if not icons:
            self._drawn = self._states
            self.set_visible(False)
            return
        start = 0
        for i, (kind, state) in enumerate(icons):
            x = start + i * (s + self.gap)
            self._icon(kind, state, x, color)
        self._drawn = self._states

    def _icon(self, kind, state, x, color):
        key = (kind, state, self.size)
        if key not in self._icon_cache:
            try:
                image, alpha = _icon_image(kind, state, self.size)
                photo = ImageTk.PhotoImage(image, master=self.window)
                mask = alpha.point(lambda value: 255 if value else 0)
                self._icon_cache[key] = (photo, mask)
            except Exception as exc:
                print(f"LauncherStatus: failed to load {kind} icon: {exc}",
                      flush=True)
                return
        photo, mask = self._icon_cache[key]
        self.canvas.create_image(x, 2, image=photo, anchor="nw")
        self._icon_masks.append((x, 2, mask))

    @staticmethod
    def _normalize_audio(value):
        # Preserve callers passing the historical bool (or None) unchanged.
        if value is None:
            return None
        if isinstance(value, tuple) and len(value) == 2:
            muted, percent = value
            try:
                return bool(muted), max(0, min(100, int(percent)))
            except (TypeError, ValueError):
                return None
        if isinstance(value, bool):
            return value, 100
        return None

    def _shape_rectangles(self):
        """Return compact scanline spans covering only the painted glyphs."""
        width, height = self._visible_width, self.size + 4
        image = Image.new("1", (max(1, width), height), 0)
        for x, y, mask in self._icon_masks:
            image.paste(1, (x, y), mask)
        rectangles = []
        for y in range(height):
            x = 0
            while x < width:
                while x < width and not image.getpixel((x, y)):
                    x += 1
                start = x
                while x < width and image.getpixel((x, y)):
                    x += 1
                if x > start:
                    rectangles.append((start, y, x - start, 1))
        return rectangles

    def set_visible(self, visible):
        """Show only while Flex is foregrounded; hiding doesn't affect focus."""
        if self._visible_width <= 12:
            if self._shown:
                self.window.withdraw()
                self._shown = False
            return False
        if visible:
            target_size = (self._visible_width, self.size + 4)
            if not self._ready or self._ready_size != target_size:
                # The owner callback must resolve Tk's wrapper to the real X11
                # window and install a glyph-only visual shape + empty input shape.
                if self.shape is None:
                    return False
                try:
                    self.window.attributes("-alpha", 0.0)
                    self.window.geometry(
                        f"{target_size[0]}x{target_size[1]}+{self._x}+{self._y}"
                    )
                    self.window.update_idletasks()
                    rectangles = self._shape_rectangles()
                    # X11 window-manager wrappers can only be resolved once
                    # mapped. Keep the surface dark during this brief setup;
                    # never expose a white, unshaped rectangle.
                    self.window.configure(bg="#241719")
                    self.canvas.configure(bg="#241719")
                    self.window.deiconify()
                    self.window.update_idletasks()
                    self._ready = bool(self.shape(
                        self.window.winfo_id(), rectangles,
                    ))
                    if self._ready:
                        self._ready_size = target_size
                except Exception as exc:
                    print(f"LauncherStatus: failed to install passive shape: {exc}",
                          flush=True)
                    self._ready = False
                if not self._ready:
                    self.window.withdraw()
                    self._shown = False
                    return False
                self.window.configure(bg="#ffffff")
                self.canvas.configure(bg="#ffffff")
                self.window.update_idletasks()
                self.window.deiconify()
                self.window.update_idletasks()
                self.window.attributes("-alpha", 1.0)
            if not self._shown:
                self.window.deiconify()
                self.window.lift()
                self._shown = True
        else:
            if self._shown:
                self.window.withdraw()
                self._shown = False
        return self._ready

    def destroy(self):
        self.window.destroy()
PYEOF
chmod 644 /usr/local/lib/tv_launcher_status.py
