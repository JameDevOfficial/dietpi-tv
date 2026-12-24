# Shared TV layout. The legacy tv_ui module remains available for the LED studio.
cat > /usr/local/lib/tv_surface.py << 'PYEOF'
import tkinter as tk
from PIL import Image, ImageOps, ImageTk
from tv_ui import draw_rounded_rect
from tv_wallpaper import accent, background_path, button_palette, current

INK = "#091323"
TEXT = "#F5FAFF"
DIM = "#CDDAEB"
SURFACE, FOCUS, SELECTED = button_palette()
ACCENT = accent()


class Deck(tk.Canvas):
    """One linear remote focus order, with a contextual preview on the left."""
    def __init__(self, parent, title, compact=False):
        super().__init__(parent, bg=INK, highlightthickness=0, borderwidth=0)
        self.pack(fill="both", expand=True)
        self.title = title
        self.compact = compact
        self.rows = []
        self.wall_key = self.wall = None
        self.bind("<Configure>", self.paint)

    def paint_wallpaper(self, path, size):
        try:
            version = path.stat().st_mtime_ns
        except OSError:
            version = None
        key = (path, version, size)
        if self.wall_key != key:
            self.wall_key, self.wall = key, None
            if version is not None:
                try:
                    with Image.open(path) as image:
                        scaled = ImageOps.fit(image, size, Image.Resampling.BILINEAR)
                        self.wall = ImageTk.PhotoImage(scaled, master=self)
                except OSError:
                    pass
        if self.wall is not None:
            self.create_image(0, 0, image=self.wall, anchor="nw")

    def show(self, rows, index, heading="", detail="", hint="↑ ↓   Browse      OK   Select      Back   Close",
             notice=""):
        self.rows, self.index = rows, index
        self.heading, self.detail, self.hint = heading, detail, hint
        self.notice = notice
        self.paint()

    def paint(self, event=None):
        w, h = self.winfo_width(), self.winfo_height()
        if not self.rows or min(w, h) < 100:
            return
        self.delete("all")
        theme = current()
        color = accent(theme)
        surface, focus, selected = button_palette(theme)
        self.paint_wallpaper(background_path(theme), (w, h))
        s = min(w/520, h/880) if self.compact else min(w/1920, h/1080)
        pad = round((32 if self.compact else 104)*s)
        def text(x, y, value, size, color=TEXT, bold=False, anchor="w", width=0):
            self.create_text(x, y, text=value, anchor=anchor, fill=color, width=width,
                             font=("DejaVu Sans", -max(12, round(size*s)), "bold" if bold else "normal"))
        if self.compact:
            left, top = pad, 160*s
            text(w-pad, 39*s, self.heading, 22, TEXT, True, anchor="e")
            text(pad, 90*s, self.title, 47, bold=True)
            text(pad, 140*s, "P L A Y B A C K", 14, DIM, True)
        else:
            left, top = w*.456, h*.12
            text(pad, h*.255, self.title, 62, bold=True)
            text(pad, h*.40, self.heading, 34, color, True, "nw", left-pad*1.7)
            text(pad, h*.54, self.detail, 27, DIM, False, "nw", left-pad*1.7)
        height = (h-top-(162 if self.compact else 135)*s)/min(10, max(6, len(self.rows)))
        start = min(max(0, self.index-4), max(0, len(self.rows)-10))
        for i, row in enumerate(self.rows[start:start+10], start):
            label, value, *meter = row
            active = i == self.index
            y = top + (i-start)*height
            if self.compact and i >= 4:
                y += 26*s
                if i == 4:
                    text(left, y-18*s, "A P P   &   S E S S I O N", 14, DIM, True)
            right = w-pad
            has_meter = bool(meter and meter[0] is not None)
            bottom = y+height-7*s
            draw_rounded_rect(self, left, y, right, bottom, 14*s, fill=selected if active else surface)
            cy = (y+bottom)/2 - (4*s if has_meter else 0)
            size = 23 if self.compact else 28
            text(left+24*s, cy, label, size, INK if active else TEXT, active)
            text(right-24*s, cy, value, size-2, INK if active else DIM, anchor="e")
            if has_meter:
                a, b = left+24*s, right-24*s
                level = min(1, max(0, meter[0]))
                for end, fill in [(b, "#657085"), (a+(b-a)*level, INK if active else color)]:
                    self.create_line(a, bottom-10*s, end, bottom-10*s, fill=fill, width=3*s, capstyle="round")
        if self.compact:
            self.create_line(pad, h-117*s, w-pad, h-117*s, fill=surface)
            text(pad, h-94*s, self.detail, 17, DIM)
            text(pad, h-64*s, self.notice or self.hint, 17, color if self.notice else TEXT)
            text(pad, h-35*s, "↑ ↓  Browse      •      Green / Back  Close", 17, DIM)
        else:
            text(pad, h-45*s, self.hint, 23, DIM)
        if len(self.rows) > 10:
            text(w-pad, h-45*s, f"{self.index+1} / {len(self.rows)}", 21, color, anchor="e")
PYEOF

cat > /usr/local/lib/tv_wallpaper.py << 'PYEOF'
"""Aurora color variants, selected in the user's launcher INI."""
from functools import lru_cache
import math
import os
from pathlib import Path
import re
import stat
import tempfile

COLORS = {
    "Midnight": "#0B1426",
    "Orange Aurora": "#241719",
    "Deep Teal": "#102D33",
    "Ink Violet": "#25213C",
    "Slate": "#242D38",
    "Forest": "#1B3029",
    "Oxblood": "#342029",
    "Graphite": "#202127",
}
ACCENTS = {
    "Midnight": "#80e8da",
    "Orange Aurora": "#ffc796",
    "Deep Teal": "#9befda",
    "Ink Violet": "#dac9ff",
    "Slate": "#c7ddf4",
    "Forest": "#bce6a0",
    "Oxblood": "#ffc3d5",
    "Graphite": "#dae1ee",
}
DEFAULT = next(iter(COLORS))
SECTION = re.compile(r"^\s*\[([^]]+)\]")
BACKGROUND_KEY = re.compile(r"^\s*(mode|color|image)\s*=\s*(.*?)\s*$", re.I)
FLEX_ACCENT = {"Titles": "Color", "Scroll Indicators": "FillColor"}
MAX_CONFIG_BYTES = 1024 * 1024


def config_path():
    return Path.home() / ".config/flex-launcher/config.ini"


def wallpaper_path(name, config=None):
    if name not in COLORS:
        raise ValueError("Unknown wallpaper color")
    path = Path(config) if config is not None else config_path()
    return path.parent / "assets" / "wallpaper" / (name.lower().replace(" ", "-") + ".jpg")


def accent(name=None):
    """Return a palette accent, defaulting to the current selection."""
    return ACCENTS[current() if name is None else name]


def button_palette(name=None):
    """Return dark, accent-tinted remote surfaces and their readable focus fill."""
    name = current() if name is None else name
    background = COLORS[name]
    accent_color = ACCENTS[name]
    base = tuple(int(background[index:index + 2], 16) for index in (1, 3, 5))
    tint = tuple(int(accent_color[index:index + 2], 16) for index in (1, 3, 5))

    def blend(amount):
        return "#" + "".join(f"{round(a * (1 - amount) + b * amount):02X}"
                             for a, b in zip(base, tint))

    return blend(.28), accent_color, blend(.60)


def background_path(name=None):
    """Return a palette's wallpaper image path, defaulting to the current selection."""
    return wallpaper_path(current() if name is None else name)


def install_wallpapers(config):
    from PIL import Image, ImageColor

    width, height = 480, 270
    fields = []
    for row in range(height):
        y = row / height
        for col in range(width):
            x = col / width
            arc = .47 - .31*x + .08*math.sin(5.2*x)
            veil = .70 - .43*x + .08*math.sin(5.2*x+.5)
            fields.append((
                math.exp(-((y-arc)/.125)**2 - ((x-.75)/.48)**2),
                math.exp(-((y-veil)/.17)**2 - ((x-.53)/.58)**2),
                math.exp(-((y-.22)/.33)**2 - ((x-.94)/.43)**2),
                math.exp(-((y-arc+.07)/.024)**2 - ((x-.70)/.38)**2),
                math.exp(-((y-veil+.06)/.047)**2 - ((x-.51)/.46)**2),
            ))
    midnight = ImageColor.getrgb(COLORS["Midnight"])
    for name, tint in COLORS.items():
        shift = [value-reference for value, reference in zip(ImageColor.getrgb(tint), midnight)]
        image = Image.new("RGB", (width, height))
        pixels = []
        for aqua, veil, violet, edge, fold in fields:
            strength = .55 + .8 * max(aqua, violet)
            if name == "Orange Aurora":
                red = 16 + 86*aqua + 38*veil + 33*violet + 41*edge + 18*fold
                green = 9 + 35*aqua + 18*veil + 10*violet + 27*edge + 13*fold
                blue = 12 + 8*aqua + 14*veil + 13*violet + 12*edge + 11*fold
                pixels.append(tuple(round(value*.83) for value in (red, green, blue)))
            else:
                red = 7 + 5*aqua + 12*veil + 39*violet + 6*edge + 3*fold
                green = 13 + 57*aqua + 27*veil + 17*violet + 21*edge + 9*fold
                blue = 29 + 49*aqua + 58*veil + 55*violet + 19*edge + 18*fold
                pixels.append(tuple(round(max(0, (value + bias*strength)*.68))
                                    for value, bias in zip((red, green, blue), shift)))
        image.putdata(pixels)
        path = wallpaper_path(name, config)
        path.parent.mkdir(parents=True, exist_ok=True)
        staged = tempfile.NamedTemporaryFile(dir=path.parent, delete=False)
        pending = Path(staged.name)
        try:
            with staged:
                image.resize((1920, 1080), Image.Resampling.BICUBIC).save(staged, "JPEG", quality=94, subsampling=0)
            pending.replace(path)
        finally:
            pending.unlink(missing_ok=True)


def read_config(path):
    flags = os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK
    with os.fdopen(os.open(path, flags), "rb") as file:
        info = os.fstat(file.fileno())
        if not stat.S_ISREG(info.st_mode):
            raise OSError("Flex configuration must be a regular file")
        raw = file.read(MAX_CONFIG_BYTES + 1)
    if len(raw) > MAX_CONFIG_BYTES:
        raise ValueError("Flex configuration is too large")
    return raw.decode("utf-8"), info


def section_span(lines, section):
    headings = [(i, match[1].casefold()) for i, line in enumerate(lines) if (match := SECTION.match(line))]
    at = [i for i, (_, name) in enumerate(headings) if name == section.casefold()]
    if len(at) > 1:
        raise ValueError(f"Flex configuration has more than one {section} section")
    if not at:
        return None
    section = at[0]
    return headings[section][0] + 1, (headings[section + 1][0] if section + 1 < len(headings) else len(lines))


def current(path=None):
    path = Path(path) if path is not None else config_path()
    try:
        info = path.lstat()
    except OSError:
        return DEFAULT
    return _current_version(path, (info.st_ino, info.st_mtime_ns, info.st_ctime_ns))


@lru_cache(maxsize=1)
def _current_version(path, _version):
    try:
        content, _ = read_config(path)
        lines = content.splitlines()
        if span := section_span(lines, "Background"):
            settings = {match[1].casefold(): match[2] for line in lines[span[0]:span[1]]
                        if (match := BACKGROUND_KEY.match(line))}
            mode = settings.get("mode", "").casefold()
            if mode == "image":
                return next((name for name in COLORS if str(wallpaper_path(name, path)) == settings.get("image")), DEFAULT)
            if mode == "color":
                color = settings.get("color", "").casefold()
                if color == "#091323":
                    return "Midnight"
                return next((name for name, value in COLORS.items() if value.casefold() == color), DEFAULT)
    except (OSError, ValueError):
        pass
    return DEFAULT


def replace_settings(lines, span, values, pattern, newline):
    start, stop = span
    if not lines[start - 1].endswith("\n"):
        lines[start - 1] += newline
    lines[start:stop] = values + [line for line in lines[start:stop] if not pattern.match(line)]


def apply(name):
    path = config_path()
    wallpaper = wallpaper_path(name, path)
    if not stat.S_ISREG(wallpaper.lstat().st_mode):
        raise OSError("Wallpaper artwork must be a regular file")
    content, info = read_config(path)
    if info.st_uid != os.geteuid():
        raise PermissionError("Flex configuration belongs to another user")
    lines = content.splitlines(keepends=True)
    newline = "\r\n" if "\r\n" in content else "\n"
    values = [f"Mode=Image{newline}", f"Image={wallpaper}{newline}", f"Color={COLORS[name]}{newline}"]
    if span := section_span(lines, "Background"):
        replace_settings(lines, span, values, BACKGROUND_KEY, newline)
    else:
        if lines and not lines[-1].endswith("\n"):
            lines[-1] += newline
        lines.extend([newline, f"[Background]{newline}", *values])
    for section, key in FLEX_ACCENT.items():
        if span := section_span(lines, section):
            replace_settings(lines, span, [f"{key}={accent(name)}{newline}"],
                             re.compile(rf"^\s*{key}\s*=", re.I), newline)

    fd, temporary = tempfile.mkstemp(prefix=".wallpaper-", dir=path.parent)
    try:
        with os.fdopen(fd, "wb") as file:
            os.fchmod(file.fileno(), stat.S_IMODE(info.st_mode))
            file.write("".join(lines).encode("utf-8"))
            file.flush()
            os.fsync(file.fileno())
        latest = path.lstat()
        if (latest.st_dev, latest.st_ino, latest.st_mtime_ns, latest.st_ctime_ns) != (
            info.st_dev, info.st_ino, info.st_mtime_ns, info.st_ctime_ns
        ):
            raise OSError("Flex configuration changed while updating wallpaper")
        os.replace(temporary, path)
    finally:
        Path(temporary).unlink(missing_ok=True)
    return name
PYEOF

cat > /usr/local/lib/tv_audio.py << 'PYEOF'
"""Session-owned PipeWire filter. Keep playback pinned to a physical sink."""
import fcntl
import json
import os
import signal
import subprocess
import time
from pathlib import Path

STATE = Path.home()/".config/flex-launcher/sound.json"
EQ = "tv.equalizer"
PLAYBACK = "tv.to-speakers"
ACTIVE_OUTPUT = "tv-filter-output"
TONE_RANGES = {"bass": (-18, 12), "treble": (-12, 6)}
BASS_FREQ = 105


def run(*args):
    try:
        return subprocess.check_output(args, text=True, timeout=3, stderr=subprocess.DEVNULL).strip()
    except (OSError, subprocess.SubprocessError):
        return ""


def objects(*args):
    try:
        result = json.loads(run(*args))
        return result if isinstance(result, list) else []
    except ValueError:
        return []


def clamp_tone(key, value):
    minimum, maximum = TONE_RANGES[key]
    return max(minimum, min(maximum, value))


def tone_fraction(key, value):
    minimum, maximum = TONE_RANGES[key]
    return (clamp_tone(key, value) - minimum) / (maximum - minimum)


def settings():
    try:
        data = json.loads(STATE.read_text())
        return {key: clamp_tone(key, int(data[key])) for key in TONE_RANGES} | {"output": str(data["output"])}
    except (OSError, ValueError, TypeError, KeyError):
        return dict(bass=0, treble=0, output="")


def save(data):
    STATE.parent.mkdir(parents=True, exist_ok=True)
    tmp = STATE.with_suffix(f".{os.getpid()}")
    tmp.write_text(json.dumps(data))
    tmp.replace(STATE)


def sink_indices():
    return {parts[1]: int(parts[0]) for line in run("pactl", "list", "short", "sinks").splitlines()
            if len(parts := line.split()) > 1 and parts[0].isdigit()}


def outputs():
    """Return routable physical sinks only; order is stable and friendly."""
    sinks = objects("pactl", "--format=json", "list", "sinks")
    found = []
    for sink in sinks:
        name = sink.get("name", "")
        props = sink.get("properties") or {}
        description = sink.get("description") or name
        if (not name or name in (EQ, "auto_null") or name.startswith("tv.")
                or str(props.get("device.class", "")).lower() == "virtual"
                or str(props.get("media.class", "")).lower() == "virtual"
                or str(props.get("node.virtual", "")).lower() == "true"):
            continue
        bus = str(props.get("device.bus", "")).lower()
        path = str(props.get("api.alsa.path", "")).lower()
        profile = str(props.get("device.profile.name", "")).lower()
        if bus == "usb":
            rank = 0
        elif any(token in f"{path} {profile}" for token in ("hdmi", "displayport")):
            rank = 1
        elif "analog" in profile or "analog" in path:
            rank = 2
        else:
            # Keep other non-virtual hardware sinks routable; metadata, not
            # a display-name keyword, is the evidence that it is a device.
            if not any(props.get(key) for key in ("device.api", "device.name", "device.bus",
                                                   "api.alsa.card", "api.alsa.path")):
                continue
            rank = 3
        found.append((rank, str(description).casefold(), name))
    return [name for _, _, name in sorted(found)]


def physical_sink(sinks, preferred=""):
    if preferred and preferred != "auto" and preferred in sinks:
        return preferred
    return next(iter(sinks), "")


def volume_sink():
    if runtime := os.environ.get("XDG_RUNTIME_DIR"):
        try:
            active = (Path(runtime) / ACTIVE_OUTPUT).read_text().strip()
        except OSError:
            return "@DEFAULT_SINK@"
        if run("pactl", "get-default-sink") == EQ and active in outputs():
            return active
    return "@DEFAULT_SINK@"


def node_id(graph_objects, name):
    for obj in graph_objects:
        if (obj.get("type", "").endswith(":Node")
                and (obj.get("info", {}).get("props") or {}).get("node.name") == name):
            return obj["id"]


def node():
    return node_id(objects("pw-dump"), EQ)


def headroom(data):
    # Leave space for the larger shelf boost; the two shelves act in
    # different frequency ranges. Flat and cut-only settings keep unity gain.
    return 10 ** (-max(0, data["bass"], data["treble"]) / 20)


def adjust(key, delta):
    data = settings()
    gain = clamp_tone(key, data[key] + delta)
    if gain == data[key]:
        return True
    data[key] = gain
    target = node()
    if target is None:
        return False
    params = f'{{ params = [ "{key}:Gain" {gain}.0 "headroom:Gain 1" {headroom(data):.8f} ] }}'
    try:
        subprocess.run(["pw-cli", "set-param", str(target), "Props", params], check=True,
                       capture_output=True, timeout=3)
    except (OSError, subprocess.SubprocessError):
        return False
    save(data)
    return True


def graph(data):
    return {
        "context.spa-libs": {"audio.convert.*": "audioconvert/libspa-audioconvert", "support.*": "support/libspa-support"},
        "context.modules": [
            {"name": "libpipewire-module-"+name} for name in ("protocol-native", "client-node", "adapter")
        ] + [{"name": "libpipewire-module-filter-chain", "args": {
            "node.description": "TV sound", "audio.channels": 2, "audio.position": ["FL", "FR"],
            "filter.graph": {
                "nodes": [{"type": "builtin", "label": "mixer", "name": "headroom",
                           "control": {"Gain 1": headroom(data)}}]
                         + [{"type": "builtin", "label": "bq_"+band+"shelf", "name": name,
                           "control": {"Freq": freq, "Q": 0.707, "Gain": float(data[name])}}
                           for name, band, freq in (("bass", "low", BASS_FREQ), ("treble", "high", 5500.0))],
                "inputs": ["headroom:In 1"], "outputs": ["treble:Out"],
                "links": [{"output": "headroom:Out", "input": "bass:In"},
                          {"output": "bass:Out", "input": "treble:In"}]},
            "capture.props": {"node.name": EQ, "media.class": "Audio/Sink", "priority.session": 1},
            "playback.props": {"node.name": PLAYBACK, "node.passive": True,
                               "target.object": data["output"], "node.dont-fallback": True,
                               "node.dont-move": True}
        }}]}


def linked_output(graph_objects, name):
    playback = node_id(graph_objects, PLAYBACK)
    target = node_id(graph_objects, name)
    if playback is None or target is None:
        return False
    ports = {obj["id"]: obj.get("info", {}).get("props") or {}
             for obj in graph_objects if obj.get("type", "").endswith(":Port")}
    linked_channels = {
        ports.get(info.get("output-port-id"), {}).get("audio.channel")
        for obj in graph_objects if obj.get("type", "").endswith(":Link")
        and (info := obj.get("info", {})).get("output-node-id") == playback
        and info.get("input-node-id") == target
        and info.get("state") in ("active", "paused")
    }
    return {"FL", "FR"} <= linked_channels


def move_inputs(source, destination, indices, graph_objects):
    if source not in indices or destination not in indices:
        return
    own_ids = {node_id(graph_objects, name) for name in (EQ, PLAYBACK)}
    for stream in objects("pactl", "-f", "json", "list", "sink-inputs"):
        props = stream.get("properties") or {}
        index = stream.get("index")
        if (index is None or index in own_ids or props.get("node.name") in (EQ, PLAYBACK)
                or stream.get("sink") != indices[source]):
            continue
        run("pactl", "move-sink-input", str(index), destination)


def route_to_filter(output):
    graph_objects = objects("pw-dump")
    indices = sink_indices()
    if EQ not in indices or output not in indices or not linked_output(graph_objects, output):
        return False
    run("pactl", "set-default-sink", EQ)
    if run("pactl", "get-default-sink") != EQ:
        return False
    move_inputs(output, EQ, indices, graph_objects)
    return True


def restore_output(output):
    indices = sink_indices()
    if output not in indices or EQ not in indices:
        return
    if run("pactl", "get-default-sink") == EQ:
        run("pactl", "set-default-sink", output)
    move_inputs(EQ, output, indices, objects("pw-dump"))


def stop_filter(process):
    if process and process.poll() is None:
        process.terminate()
        try:
            process.wait(timeout=2)
        except subprocess.TimeoutExpired:
            process.kill()
            process.wait()


def supervise(config):
    process, active = None, ""
    output_file = config.with_name(ACTIVE_OUTPUT)
    output_file.unlink(missing_ok=True)
    routed = False
    try:
        while True:
            time.sleep(1)
            data, sinks = settings(), outputs()
            output = physical_sink(sinks, data["output"] or "auto")
            if process and process.poll() is None and active == output:
                if not routed:
                    routed = route_to_filter(output)
                    if routed:
                        output_file.write_text(output)
                    if not routed and time.monotonic() > ready_deadline:
                        stop_filter(process)
                continue
            if process and process.poll() is None:
                restore_output(output)
                stop_filter(process)
            output_file.unlink(missing_ok=True)
            if not output:
                continue
            active = output
            runtime_data = dict(data, output=output)
            config.write_text(json.dumps(graph(runtime_data)))
            try:
                process = subprocess.Popen(["pipewire", "-c", str(config)])
            except OSError:
                return
            routed = False
            ready_deadline = time.monotonic() + 8
    finally:
        restore_output(physical_sink(outputs(), active))
        stop_filter(process)
        output_file.unlink(missing_ok=True)


def exit_on_signal(_signum, _frame):
    raise SystemExit


if __name__ == "__main__":
    runtime = Path(os.environ["XDG_RUNTIME_DIR"])
    with (runtime/"tv-filter.lock").open("w") as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            raise SystemExit
        signal.signal(signal.SIGTERM, exit_on_signal)
        signal.signal(signal.SIGHUP, exit_on_signal)
        supervise(runtime/"tv-filter.conf")
PYEOF
