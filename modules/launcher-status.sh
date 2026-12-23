# Install the non-interactive Flex launcher status overlay.
cat > /usr/local/lib/tv_launcher_status.py <<'PYEOF'
"""Small click-through status row for the Flex launcher clock area.

The owner supplies state and visibility; this module deliberately starts no
poller and does not decide when Flex is foregrounded.
"""
import json
import os
from pathlib import Path
import re
import subprocess
import tkinter as tk


def _command(args, timeout=0.7):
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


def _muted():
    try:
        import tv_audio
        sink = tv_audio.volume_sink()
        if not sink:
            return None
        value = _command(["pactl", "get-sink-mute", sink], timeout=0.8)
        match = re.search(r"\b(yes|no)\s*$", value, re.IGNORECASE)
        return match.group(1).lower() == "yes" if match else None
    except (ImportError, OSError, subprocess.SubprocessError, AttributeError):
        return None


def read_status():
    """Return (network, bluetooth_connected, muted); audio may be unavailable."""
    return _network(), _bluetooth_connected(), _muted()


class LauncherStatus:
    """Draw network, connected Bluetooth, and audio state in a Tk child window.

    parent is the owner's Tk root. x/y are screen coordinates and should be
    chosen from the measured Flex clock bounds on the target display.
    """

    def __init__(self, parent, x=0, y=0, size=22, gap=9,
                 background="#241719", shape=None):
        self.parent = parent
        self.size = size
        self.gap = gap
        self.shape = shape
        self._states = ("", False, None, "#ffc796")
        self._drawn = None
        self._ready = False
        self._ready_size = None
        self._visible_width = 12
        self._display = None
        self._shown = False
        self._x, self._y = int(x), int(y)
        self.window = tk.Toplevel(parent)
        self.window.withdraw()
        self.window.overrideredirect(True)
        self.window.attributes("-topmost", True)
        self.window.attributes("-alpha", 0.0)
        self.window.title("Launcher Status")
        self.window.configure(takefocus=0)
        self.window.configure(bg=background)
        self.canvas = tk.Canvas(
            self.window, bg=background, highlightthickness=0, bd=0,
            width=size * 3 + gap * 2 + 12, height=size + 8,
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
        self.move(width - inset - self._visible_width,
                  inset + 2 * font_size + below_clock)

    def move(self, x, y):
        self._x, self._y = int(x), int(y)
        self.window.geometry(f"+{self._x}+{self._y}")

    def set_background(self, color):
        """Update the solid fill used by the native rounded window shape."""
        self.window.configure(bg=color)
        self.canvas.configure(bg=color)

    def update(self, network, bluetooth, muted, accent):
        """Update state. network is 'ethernet', 'wifi', or false/None."""
        self._states = (network, bool(bluetooth), muted, accent)
        if self._states != self._drawn:
            self._draw()

    def _draw(self):
        network, bluetooth, muted, color = self._states
        c, s = self.canvas, self.size
        c.delete("all")
        icons = []
        if network in ("ethernet", "wifi"):
            icons.append(("network", network))
        if bluetooth:
            icons.append(("bluetooth", ""))
        if muted is not None:
            icons.append(("audio", "muted" if muted else "sound"))
        row_width = len(icons) * s + max(0, len(icons) - 1) * self.gap + 12
        self._visible_width = row_width
        if self._display:
            width, height, font_size, margin, below_clock = self._display
            inset = round(height * margin)
            self.move(width - inset - row_width,
                      inset + 2 * font_size + below_clock)
        self.canvas.configure(width=row_width, height=s + 8)
        if not icons:
            self._drawn = self._states
            self.set_visible(False)
            return
        start = row_width - 6 - len(icons) * s - max(0, len(icons)-1) * self.gap
        for i, (kind, state) in enumerate(icons):
            x = start + i * (s + self.gap)
            self._icon(kind, state, x, color)
        self._drawn = self._states

    def _icon(self, kind, state, x, color):
        c = self.canvas
        s = self.size
        p = max(2, s * 0.12)
        opts = dict(fill="", outline=color, width=1.7)
        def line(*points):
            c.create_line(*points, fill=color, width=1.7, capstyle=tk.ROUND,
                          joinstyle=tk.ROUND)
        if kind == "network" and state == "wifi":
            c.create_arc(x+p, p, x+s-p, s*1.35, start=45, extent=90,
                         style=tk.ARC, **opts)
            c.create_arc(x+s*.29, s*.29, x+s*.71, s*.92, start=45,
                         extent=90, style=tk.ARC, **opts)
            c.create_oval(x+s*.46, s*.78, x+s*.54, s*.86,
                          fill=color, outline=color)
        elif kind == "network":
            c.create_rectangle(x+p, s*.25, x+s-p, s*.78, **opts)
            line(x+s*.28, s*.78, x+s*.28, s*.91,
                 x+s*.72, s*.91, x+s*.72, s*.78)
            for j in range(3):
                c.create_oval(x+s*(.31+j*.16), s*.38, x+s*(.36+j*.16),
                              s*.43, fill=color, outline=color)
        elif kind == "bluetooth":
            line(x+s*.5, p, x+s*.5, s-p, x+s*.77, s*.28,
                 x+s*.32, s*.68, x+s*.5, s-p, x+s*.77, s*.72,
                 x+s*.32, s*.32, x+s*.5, p, x+s*.77, s*.28)
        else:
            line(x+p, s*.4, x+s*.35, s*.4, x+s*.58, s*.23,
                 x+s*.58, s*.77, x+s*.35, s*.6, x+p, s*.6, x+p, s*.4)
            if state == "muted":
                line(x+s*.7, s*.38, x+s*.91, s*.62)
                line(x+s*.91, s*.38, x+s*.7, s*.62)
            else:
                c.create_arc(x+s*.46, s*.3, x+s*.95, s*.7,
                             start=290, extent=140, style=tk.ARC, **opts)

    def set_visible(self, visible):
        """Show only while Flex is foregrounded; hiding doesn't affect focus."""
        if self._visible_width <= 12:
            if self._shown:
                self.window.withdraw()
                self._shown = False
            return False
        if visible:
            target_size = (self._visible_width, self.size + 8)
            if not self._ready or self._ready_size != target_size:
                # The owner callback must resolve Tk's wrapper to the real X11
                # window and install a rounded visual shape + empty input shape.
                if self.shape is None:
                    return False
                try:
                    self.window.attributes("-alpha", 0.0)
                    self.window.geometry(
                        f"{target_size[0]}x{target_size[1]}+{self._x}+{self._y}"
                    )
                    self.window.deiconify()
                    self.window.update_idletasks()
                    self._ready = bool(self.shape(
                        self.window.winfo_id(), *target_size, (self.size + 8) // 2,
                    ))
                    if self._ready:
                        self._ready_size = target_size
                except Exception:
                    self._ready = False
                if not self._ready:
                    return False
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
