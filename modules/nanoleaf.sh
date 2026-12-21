# --- 8. Nanoleaf Ambient Daemon & 10-Foot Studio GUI ---
log "Installing Nanoleaf X11 background daemon and 10-foot Options Studio GUI..."

cat > /usr/local/bin/nanoleaf-daemon << 'PYEOF'
#!/usr/bin/env python3
"""
Background Nanoleaf USB HID (37FA:8202) Screen Mirror & Lighting Daemon for DietPi X11.
- Captures X11 screen edges via mss with minimal CPU usage.
- Protects against USB full-white current brownouts with Adaptive Power Limiting & auto-reconnect.
- Exposes a local Unix domain socket for live control & preview from Options -> Nanoleaf LEDs.
"""
import json
import os
import socket
import threading
import time
from queue import Empty, Queue
from time import monotonic

import hid
import mss
import numpy as np
from PIL import Image

VID = 0x37FA
PID = 0x8202
USB_PACKET_SIZE = 64
RGB_COMMAND = 0x02

CONFIG_DIR = os.path.expanduser("~/.config/nanoleaf")
CONFIG_FILE = os.path.join(CONFIG_DIR, "config.json")
RUNTIME_DIR = os.environ.get("XDG_RUNTIME_DIR") or f"/run/user/{os.getuid()}"
if not os.path.isdir(RUNTIME_DIR) or not os.access(RUNTIME_DIR, os.W_OK):
    RUNTIME_DIR = "/tmp"
SOCK_PATH = os.path.join(RUNTIME_DIR, "nanoleaf.sock")
PREVIEW_PATH = "/dev/shm/nanoleaf-preview.jpg"

DEFAULT_CONFIG = {
    "mode": "mirror",
    "static_color": [255, 145, 45],
    "top": [20, 54],
    "right": [55, 74],
    "bottom": [0, 0],
    "left": [0, 19],
    "max_brightness": 85,
    "adaptive_guard": True,
    "detect_letterbox": False,
    "saturation_boost": 1.40,
    "gamma_correction": 0.80,
    "min_brightness": 15,
    "color_smoothing": 0.50,
    "capture_scale": 2.0,
    "sample_range_scale": 1.0,
    "rgb_r": 100,
    "rgb_g": 100,
    "rgb_b": 100,
    "cmy_c": 0,
    "cmy_m": 0,
    "cmy_y": 0,
    "fps": 30.0,
}


def compute_led_count(cfg):
    pts = [
        cfg["top"][0], cfg["top"][1],
        cfg["right"][0], cfg["right"][1],
        cfg["bottom"][0], cfg["bottom"][1],
        cfg["left"][0], cfg["left"][1],
    ]
    return max(1, max(int(p) for p in pts) + 1)


class NanoleafUSB:
    def __init__(self, led_count=75):
        self.dev = None
        self.lock = threading.Lock()
        self.led_count = led_count
        self.max_total_brightness = 85.0
        self.adaptive_guard = True
        self.adaptive_cap = 100.0
        self.brownout_trips = 0
        self.last_load_ratio = 0.0
        self.last_connect_attempt = 0.0
        self.last_error = ""

    @property
    def is_connected(self):
        return self.dev is not None

    @property
    def effective_brightness_limit(self):
        if self.adaptive_guard:
            return min(self.max_total_brightness, self.adaptive_cap)
        return self.max_total_brightness

    @property
    def rgb_bytes(self):
        return self.led_count * 3

    def update_led_count(self, count):
        self.led_count = max(1, int(count))

    def set_max_total_brightness(self, value):
        self.max_total_brightness = max(20.0, min(100.0, float(value)))

    def set_adaptive_guard(self, enabled):
        self.adaptive_guard = bool(enabled)
        if not self.adaptive_guard:
            self.adaptive_cap = 100.0

    def reset_adaptive_cap(self):
        self.adaptive_cap = 100.0
        self.brownout_trips = 0

    def ensure_open(self):
        if self.dev is not None:
            return True
        now = monotonic()
        if now - self.last_connect_attempt < 1.0:
            return False
        self.last_connect_attempt = now
        device = hid.device()
        try:
            device.open(VID, PID)
            device.set_nonblocking(True)
            self.dev = device
            self.last_error = ""
            print(f"[NANOLEAF] Connected USB HID {VID:04X}:{PID:04X}", flush=True)
            return True
        except Exception as e:
            self.last_error = str(e)
            try:
                device.close()
            except Exception:
                pass
            return False

    def close(self):
        if self.dev is None:
            return
        try:
            self.dev.close()
        except Exception:
            pass
        self.dev = None

    def make_rgb_message(self, rgb):
        expected_bytes = self.rgb_bytes
        if len(rgb) != expected_bytes:
            raise ValueError(f"Expected {expected_bytes} RGB bytes, got {len(rgb)}")
        return bytes([RGB_COMMAND, expected_bytes >> 8, expected_bytes & 0xFF]) + rgb

    @staticmethod
    def fragment(message):
        packets = []
        for offset in range(0, len(message), USB_PACKET_SIZE):
            packet = b"\x00" + message[offset:offset + USB_PACKET_SIZE]
            packets.append(packet.ljust(USB_PACKET_SIZE + 1, b"\x00"))
        return packets

    def limit_total_brightness(self, rgb):
        if not rgb:
            return rgb
        limit = max(0.10, min(1.0, self.effective_brightness_limit / 100.0))
        max_total = self.rgb_bytes * 255.0 * limit
        total = sum(rgb)
        self.last_load_ratio = total / max(1.0, self.rgb_bytes * 255.0)
        if total <= max_total or total <= 0:
            return rgb
        scale = max_total / total
        self.last_load_ratio = (total * scale) / max(1.0, self.rgb_bytes * 255.0)
        return bytes(int(v * scale) for v in rgb)

    def send_rgb(self, rgb):
        rgb = self.limit_total_brightness(rgb)
        max_val = 230
        swapped = bytearray()
        for i in range(0, len(rgb), 3):
            r = min(rgb[i], max_val)
            g = min(rgb[i + 1], max_val)
            b = min(rgb[i + 2], max_val)
            swapped.extend((g, r, b))  # GRB order

        message = self.make_rgb_message(bytes(swapped))
        packets = self.fragment(message)

        with self.lock:
            if not self.ensure_open():
                return
            for packet in packets:
                try:
                    res = self.dev.write(packet)
                    if res < 0:
                        raise OSError("HID write returned -1 (device reset)")
                except Exception as e:
                    self.last_error = str(e)
                    # If disconnect happened under heavy load (>45% total RGB current), step down safe ceiling
                    if self.adaptive_guard and self.last_load_ratio > 0.45:
                        self.brownout_trips += 1
                        new_cap = max(35.0, round(self.last_load_ratio * 100.0 - 6.0, 1))
                        if new_cap < self.adaptive_cap:
                            self.adaptive_cap = new_cap
                        print(
                            f"[NANOLEAF] USB brownout detected at {self.last_load_ratio*100:.0f}% load -> "
                            f"adaptive ceiling set to {self.adaptive_cap:.0f}%",
                            flush=True,
                        )
                    self.close()
                    return


class X11ScreenSampler:
    def __init__(self, cfg):
        self.sct = None
        self.led_count = compute_led_count(cfg)
        self.smoothed_led_colors = None
        self.last_preview_img = None
        self.measured_fps = 0.0
        self._fps_frames = 0
        self._fps_t0 = monotonic()
        self.letterbox_enabled = False
        self._reset_letterbox_detection()
        self.apply_config(cfg)

    def apply_config(self, cfg):
        new_count = compute_led_count(cfg)
        if new_count != self.led_count:
            self.led_count = new_count
            self.smoothed_led_colors = None
        self.top_range = tuple(cfg["top"])
        self.right_range = tuple(cfg["right"])
        self.bottom_range = tuple(cfg["bottom"])
        self.left_range = tuple(cfg["left"])
        self.saturation_boost = float(cfg["saturation_boost"])
        self.gamma_correction = float(cfg["gamma_correction"])
        self.min_brightness = int(cfg["min_brightness"])
        self.color_smoothing = float(cfg["color_smoothing"])
        self.capture_scale = max(1.0, float(cfg["capture_scale"]))
        self.sample_range_scale = max(0.25, float(cfg["sample_range_scale"]))
        letterbox_enabled = cfg.get("detect_letterbox") is True
        if letterbox_enabled != self.letterbox_enabled:
            self.letterbox_enabled = letterbox_enabled
            self._reset_letterbox_detection()

    def _reset_letterbox_detection(self):
        self.letterbox_active = None
        self.letterbox_pending = None
        self.letterbox_pending_frames = 0
        self.letterbox_misses = 0

    def _ensure_mss(self):
        if self.sct is None:
            os.environ.setdefault("DISPLAY", ":0")
            self.sct = mss.mss()

    def detect_letterbox_bars(self, img):
        if not self.letterbox_enabled or img is None or img.ndim != 3:
            return None
        height, width, channels = img.shape
        if height < 32 or width < 32 or channels < 3:
            return None

        rgb = img[:, :, :3].astype(np.float32, copy=False)
        luma = (
            rgb[:, :, 0] * 0.2126
            + rgb[:, :, 1] * 0.7152
            + rgb[:, :, 2] * 0.0722
        )
        row_mean = luma.mean(axis=1)
        row_std = luma.std(axis=1)
        near_black_rows = (row_mean <= 12.0) & (row_std <= 15.0)
        min_bar = max(2, int(height * 0.03))
        max_bar = int(height * 0.25)

        top = 0
        while top < max_bar and near_black_rows[top]:
            top += 1
        bottom = 0
        while bottom < max_bar and near_black_rows[height - 1 - bottom]:
            bottom += 1

        if top < min_bar or bottom < min_bar or abs(top - bottom) > max(2, int(height * 0.02)):
            return None

        content = luma[top:height - bottom, :]
        if content.size == 0 or float(content.mean()) < 36.0 or float((content > 24.0).mean()) < 0.20:
            return None
        return top, bottom

    def _letterbox_bars_match(self, first, second, height):
        tolerance = max(2, int(height * 0.01))
        return abs(first[0] - second[0]) <= tolerance and abs(first[1] - second[1]) <= tolerance

    def update_letterbox_detection(self, img):
        candidate = self.detect_letterbox_bars(img)
        if candidate is None:
            self.letterbox_pending = None
            self.letterbox_pending_frames = 0
            if self.letterbox_active is not None:
                self.letterbox_misses += 1
                if self.letterbox_misses >= 8:
                    self.letterbox_active = None
                    self.letterbox_misses = 0
            return self.letterbox_active

        self.letterbox_misses = 0
        height = img.shape[0]
        if self.letterbox_active is not None and self._letterbox_bars_match(self.letterbox_active, candidate, height):
            self.letterbox_pending = None
            self.letterbox_pending_frames = 0
            return self.letterbox_active

        if self.letterbox_pending is not None and self._letterbox_bars_match(self.letterbox_pending, candidate, height):
            self.letterbox_pending_frames += 1
        else:
            self.letterbox_pending = candidate
            self.letterbox_pending_frames = 1

        if self.letterbox_pending_frames >= 8:
            self.letterbox_active = self.letterbox_pending
            self.letterbox_pending = None
            self.letterbox_pending_frames = 0
        return self.letterbox_active

    def filter_letterbox_samples(self, samples, edge_type, bars, image_height):
        if bars is None:
            return samples
        top, bottom = bars
        if edge_type == "top":
            return [(0, 0, 0) for _ in samples] if top > 0 else samples
        if edge_type == "bottom":
            return [(0, 0, 0) for _ in samples] if bottom > 0 else samples
        if edge_type not in ("left", "right") or image_height <= 0:
            return samples

        filtered = []
        count = len(samples)
        for index, color in enumerate(samples):
            position = (index + 0.5) / count
            if edge_type == "left":
                position = 1.0 - position
            y = position * image_height
            if y < top or y >= image_height - bottom:
                filtered.append((0, 0, 0))
            else:
                filtered.append(color)
        return filtered

    def calculate_sample_radius(self, width, height, edge_type, count):
        if count <= 0:
            return 1
        pixels_per_led = (width if edge_type in ("top", "bottom") else height) / float(count)
        return max(1, int(round(pixels_per_led * 0.5 * self.sample_range_scale)))

    def process_color(self, r, g, b):
        rf, gf, bf = r / 255.0, g / 255.0, b / 255.0
        max_c = max(rf, gf, bf)
        min_c = min(rf, gf, bf)
        luma = 0.2126 * rf + 0.7152 * gf + 0.0722 * bf

        if max_c > min_c:
            rf = luma + (rf - luma) * self.saturation_boost
            gf = luma + (gf - luma) * self.saturation_boost
            bf = luma + (bf - luma) * self.saturation_boost

        rf = max(0.0, min(1.0, rf)) ** self.gamma_correction
        gf = max(0.0, min(1.0, gf)) ** self.gamma_correction
        bf = max(0.0, min(1.0, bf)) ** self.gamma_correction

        floor = self.min_brightness if max_c > 0.05 else 0
        return (
            min(255, int(max(floor, rf * 255))),
            min(255, int(max(floor, gf * 255))),
            min(255, int(max(floor, bf * 255))),
        )

    def capture_frame(self):
        try:
            self._ensure_mss()
            mon = self.sct.monitors[1] if len(self.sct.monitors) > 1 else self.sct.monitors[0]
            raw = self.sct.grab(mon)
            # Fast BGRA -> RGB + integer stride downscale
            step = max(1, int(round(self.capture_scale)))
            arr = np.asarray(raw, dtype=np.uint8)[::step, ::step, 2::-1]

            self._fps_frames += 1
            now = monotonic()
            if now - self._fps_t0 >= 1.5:
                self.measured_fps = self._fps_frames / (now - self._fps_t0)
                self._fps_frames = 0
                self._fps_t0 = now
            return arr
        except Exception:
            try:
                if self.sct is not None:
                    self.sct.close()
            except Exception:
                pass
            self.sct = None
            return None

    def sample_edge(self, img, edge_type, count):
        if count <= 0:
            return []
        h, w, _ = img.shape
        depth_x = max(1, int(w * 0.12))
        depth_y = max(1, int(h * 0.12))
        radius = self.calculate_sample_radius(w, h, edge_type, count)
        colors = []

        for i in range(count):
            t = (i + 0.5) / count
            if edge_type == "top":
                cx = int(t * w)
                box = img[0:depth_y, max(0, cx - radius):min(w, cx + radius + 1)]
            elif edge_type == "right":
                cy = int(t * h)
                box = img[max(0, cy - radius):min(h, cy + radius + 1), w - depth_x:w]
            elif edge_type == "bottom":
                cx = int((1.0 - t) * w)
                box = img[h - depth_y:h, max(0, cx - radius):min(w, cx + radius + 1)]
            elif edge_type == "left":
                cy = int(t * h)
                box = img[max(0, cy - radius):min(h, cy + radius + 1), 0:depth_x]
            else:
                box = np.empty((0, 0, 3), dtype=img.dtype)

            if box.size == 0:
                colors.append((0, 0, 0))
            else:
                avg = box.mean(axis=(0, 1))
                colors.append(self.process_color(avg[0], avg[1], avg[2]))
        return colors

    def capture(self):
        img_np = self.capture_frame()
        if img_np is None:
            return bytes([0] * (self.led_count * 3))

        self.last_preview_img = img_np
        letterbox_bars = self.update_letterbox_detection(img_np)
        led_buffer = [(0, 0, 0)] * self.led_count

        def apply_range(rng, edge_type):
            start, end = rng
            if start == 0 and end == 0 and edge_type == "bottom":
                return
            step = 1 if start <= end else -1
            indices = list(range(start, end + step, step))
            samples = self.sample_edge(img_np, edge_type, len(indices))
            if edge_type == "left":
                samples.reverse()
            samples = self.filter_letterbox_samples(samples, edge_type, letterbox_bars, img_np.shape[0])
            for idx, color in zip(indices, samples):
                if 0 <= idx < self.led_count:
                    led_buffer[idx] = color

        apply_range(self.top_range, "top")
        apply_range(self.right_range, "right")
        apply_range(self.bottom_range, "bottom")
        apply_range(self.left_range, "left")

        if self.smoothed_led_colors is None or len(self.smoothed_led_colors) != self.led_count:
            self.smoothed_led_colors = [tuple(float(v) for v in c) for c in led_buffer]
        else:
            alpha = self.color_smoothing
            inv = 1.0 - alpha
            self.smoothed_led_colors = [
                (old[0] * inv + new[0] * alpha, old[1] * inv + new[1] * alpha, old[2] * inv + new[2] * alpha)
                for old, new in zip(self.smoothed_led_colors, led_buffer)
            ]

        out = bytearray()
        for r, g, b in self.smoothed_led_colors:
            out.extend((int(max(0, min(255, r))), int(max(0, min(255, g))), int(max(0, min(255, b)))))
        return bytes(out)


class NanoleafDaemon:
    def __init__(self):
        self.cfg = self.load_config()
        self.led_count = compute_led_count(self.cfg)
        self.device = NanoleafUSB(self.led_count)
        self.sampler = X11ScreenSampler(self.cfg)
        self.chase_index = 0
        self.last_led_rgb = bytes([0] * (self.led_count * 3))
        self.gui_watch_until = 0.0
        self.last_preview_write = 0.0
        self.cmd_queue = Queue()
        self.running = True
        self.apply_config_to_workers()

    def load_config(self):
        os.makedirs(CONFIG_DIR, exist_ok=True)
        cfg = json.loads(json.dumps(DEFAULT_CONFIG))
        if os.path.exists(CONFIG_FILE):
            try:
                with open(CONFIG_FILE, "r") as f:
                    loaded = json.load(f)
                cfg.update(loaded)
            except Exception as e:
                print(f"[NANOLEAF] Config load error: {e}", flush=True)
        else:
            self.save_config(cfg)
        return cfg

    def save_config(self, cfg=None):
        os.makedirs(CONFIG_DIR, exist_ok=True)
        data = cfg if cfg is not None else self.cfg
        tmp = CONFIG_FILE + ".tmp"
        with open(tmp, "w") as f:
            json.dump(data, f, indent=4)
        os.replace(tmp, CONFIG_FILE)

    def apply_config_to_workers(self):
        self.led_count = compute_led_count(self.cfg)
        self.device.update_led_count(self.led_count)
        self.device.set_max_total_brightness(self.cfg["max_brightness"])
        self.device.set_adaptive_guard(self.cfg.get("adaptive_guard", True))
        self.sampler.apply_config(self.cfg)

    def apply_color_tones(self, rgb):
        r_gain = float(self.cfg["rgb_r"]) / 100.0
        g_gain = float(self.cfg["rgb_g"]) / 100.0
        b_gain = float(self.cfg["rgb_b"]) / 100.0
        c_fac = 1.0 - float(self.cfg["cmy_c"]) / 100.0
        m_fac = 1.0 - float(self.cfg["cmy_m"]) / 100.0
        y_fac = 1.0 - float(self.cfg["cmy_y"]) / 100.0

        if (r_gain, g_gain, b_gain, c_fac, m_fac, y_fac) == (1.0, 1.0, 1.0, 1.0, 1.0, 1.0):
            return rgb

        out = bytearray(len(rgb))
        for i in range(0, len(rgb), 3):
            out[i]     = int(max(0, min(255, rgb[i] * r_gain * c_fac)))
            out[i + 1] = int(max(0, min(255, rgb[i + 1] * g_gain * m_fac)))
            out[i + 2] = int(max(0, min(255, rgb[i + 2] * b_gain * y_fac)))
        return bytes(out)

    def generate_mapping_test_colors(self):
        buf = [(0, 0, 0)] * self.led_count
        def fill(rng, col):
            s, e = rng
            if s == 0 and e == 0:
                return
            step = 1 if s <= e else -1
            for i in range(s, e + step, step):
                if 0 <= i < self.led_count:
                    buf[i] = col
        fill(self.sampler.top_range, (255, 0, 0))
        fill(self.sampler.right_range, (0, 255, 0))
        fill(self.sampler.bottom_range, (0, 0, 255))
        fill(self.sampler.left_range, (255, 255, 0))
        out = bytearray()
        for r, g, b in buf:
            out.extend((r, g, b))
        return bytes(out)

    def generate_chase_color(self):
        rgb = bytearray(self.led_count * 3)
        idx = self.chase_index % self.led_count
        rgb[idx * 3:idx * 3 + 3] = b"\x00\xff\x00"
        return bytes(rgb)

    def start_ipc_server(self):
        try:
            if os.path.exists(SOCK_PATH):
                os.unlink(SOCK_PATH)
        except Exception:
            pass

        srv = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        srv.bind(SOCK_PATH)
        os.chmod(SOCK_PATH, 0o600)
        srv.listen(8)

        def accept_loop():
            while self.running:
                try:
                    conn, _ = srv.accept()
                    threading.Thread(target=self.handle_client, args=(conn,), daemon=True).start()
                except Exception:
                    time.sleep(0.1)

        threading.Thread(target=accept_loop, daemon=True).start()

    def handle_client(self, conn):
        try:
            data = b""
            while b"\n" not in data and len(data) < 65536:
                chunk = conn.recv(4096)
                if not chunk:
                    break
                data += chunk
            req = json.loads(data.decode("utf-8").strip())
            cmd = req.get("cmd")

            if cmd == "get_status":
                self.gui_watch_until = monotonic() + 2.5
                leds = [
                    [self.last_led_rgb[i], self.last_led_rgb[i + 1], self.last_led_rgb[i + 2]]
                    for i in range(0, len(self.last_led_rgb), 3)
                ]
                resp = {
                    "ok": True,
                    "connected": self.device.is_connected,
                    "last_error": self.device.last_error,
                    "fps": round(self.sampler.measured_fps, 1),
                    "effective_cap": round(self.device.effective_brightness_limit, 1),
                    "adaptive_cap": round(self.device.adaptive_cap, 1),
                    "brownout_trips": self.device.brownout_trips,
                    "load_pct": round(self.device.last_load_ratio * 100.0, 1),
                    "led_count": self.led_count,
                    "leds": leds,
                    "config": self.cfg,
                }
            elif cmd == "update":
                patch = req.get("patch", {})
                self.cmd_queue.put(("update", patch))
                resp = {"ok": True}
            elif cmd == "reset_brownout":
                self.cmd_queue.put(("reset_brownout", None))
                resp = {"ok": True}
            elif cmd == "reset_defaults":
                self.cmd_queue.put(("reset_defaults", None))
                resp = {"ok": True}
            else:
                resp = {"ok": False, "error": "Unknown command"}

            conn.sendall((json.dumps(resp) + "\n").encode("utf-8"))
        except Exception as e:
            try:
                conn.sendall((json.dumps({"ok": False, "error": str(e)}) + "\n").encode("utf-8"))
            except Exception:
                pass
        finally:
            conn.close()

    def run(self):
        self.start_ipc_server()
        fps = max(5.0, float(self.cfg.get("fps", 30.0)))
        frame_period = 1.0 / fps
        next_frame = monotonic()

        while self.running:
            while True:
                try:
                    kind, payload = self.cmd_queue.get_nowait()
                    if kind == "update":
                        self.cfg.update(payload)
                        self.apply_config_to_workers()
                        self.save_config()
                    elif kind == "reset_brownout":
                        self.device.reset_adaptive_cap()
                    elif kind == "reset_defaults":
                        self.cfg = json.loads(json.dumps(DEFAULT_CONFIG))
                        self.device.reset_adaptive_cap()
                        self.apply_config_to_workers()
                        self.save_config()
                except Empty:
                    break

            now = monotonic()
            mode = self.cfg.get("mode", "mirror")

            if mode == "off":
                rgb = bytes([0] * (self.led_count * 3))
                self.last_led_rgb = rgb
                self.device.send_rgb(rgb)
                time.sleep(0.08)

            elif mode == "static":
                col = tuple(int(max(0, min(255, c))) for c in self.cfg.get("static_color", [255, 145, 45]))
                rgb = self.apply_color_tones(bytes(col) * self.led_count)
                self.last_led_rgb = rgb
                self.device.send_rgb(rgb)
                time.sleep(0.05)

            elif mode == "config_test":
                rgb = self.generate_mapping_test_colors()
                self.last_led_rgb = rgb
                self.device.send_rgb(rgb)
                time.sleep(0.05)

            elif mode == "chase":
                if now >= next_frame:
                    rgb = self.generate_chase_color()
                    self.last_led_rgb = rgb
                    self.device.send_rgb(rgb)
                    self.chase_index = (self.chase_index + 1) % self.led_count
                    next_frame = now + 0.08

            else:  # mirror
                if now >= next_frame:
                    rgb = self.apply_color_tones(self.sampler.capture())
                    self.last_led_rgb = rgb
                    self.device.send_rgb(rgb)

                    if now < self.gui_watch_until and (now - self.last_preview_write) >= 0.12:
                        if self.sampler.last_preview_img is not None:
                            try:
                                img = Image.fromarray(self.sampler.last_preview_img).resize((384, 216), Image.Resampling.BILINEAR)
                                tmp_img = PREVIEW_PATH + ".tmp"
                                img.save(tmp_img, format="JPEG", quality=78)
                                os.replace(tmp_img, PREVIEW_PATH)
                                self.last_preview_write = now
                            except Exception:
                                pass
                    next_frame = now + frame_period

            time.sleep(0.002)


if __name__ == "__main__":
    NanoleafDaemon().run()
PYEOF
chmod +x /usr/local/bin/nanoleaf-daemon

# 8b. 10-Foot Nanoleaf Studio GUI (/usr/local/bin/tv-nanoleaf)
cat > /usr/local/bin/tv-nanoleaf << 'PYEOF'
#!/usr/bin/env python3
import json
import os
import socket
import subprocess
import sys
import tkinter as tk
from tkinter import colorchooser

sys.path.insert(0, "/usr/local/lib")
from tv_ui import (
    AMBER,
    AMBER_SOFT,
    BG_CANVAS,
    BG_CARD,
    BG_ELEVATED,
    BG_FOCUS,
    BORDER_SUB,
    CORAL,
    IVORY,
    MINT,
    PillBadge,
    RoundedCard,
    RoundedMeter,
    STONE,
    draw_rounded_rect,
)

RUNTIME_DIR = os.environ.get("XDG_RUNTIME_DIR") or f"/run/user/{os.getuid()}"
if not os.path.isdir(RUNTIME_DIR) or not os.access(RUNTIME_DIR, os.W_OK):
    RUNTIME_DIR = "/tmp"
SOCK_PATH = os.path.join(RUNTIME_DIR, "nanoleaf.sock")
PREVIEW_PATH = "/dev/shm/nanoleaf-preview.jpg"

SWATCHES = [
    ("Warm Candle",   [255, 138, 36]),
    ("Cinema 6500K",  [255, 244, 228]),
    ("Sunset Amber",  [255, 92, 24]),
    ("Crimson Glow",  [235, 32, 52]),
    ("Forest Sage",   [34, 211, 130]),
    ("Lagoon Cyan",   [20, 210, 235]),
    ("Deep Cobalt",   [45, 105, 255]),
    ("Royal Violet",  [168, 85, 247]),
    ("Pure White",    [255, 255, 255]),
]


def ipc_call(payload):
    try:
        s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        s.settimeout(0.6)
        s.connect(SOCK_PATH)
        s.sendall((json.dumps(payload) + "\n").encode("utf-8"))
        data = b""
        while b"\n" not in data:
            chunk = s.recv(8192)
            if not chunk:
                break
            data += chunk
        s.close()
        return json.loads(data.decode("utf-8").strip())
    except Exception as e:
        return {"ok": False, "error": str(e)}


class NanoleafStudioApp(tk.Tk):
    def __init__(self):
        super().__init__()
        self.title("Nanoleaf Ambient Studio")
        self.configure(bg=BG_CANVAS)
        self.attributes("-fullscreen", True)
        self.bind("<Escape>", lambda e: self.destroy())
        self.bind("<Alt-F4>", lambda e: self.destroy())

        self.cfg = {}
        self.live_leds = []
        self.preview_photo = None
        self.tab_idx = 0
        self.row_idx = 0
        self.swatch_idx = 0

        self.tabs = [
            "01  Mode & Power",
            "02  Color & Tone",
            "03  Capture & Zones",
        ]

        # Ensure background daemon is running
        if not ipc_call({"cmd": "get_status"}).get("ok"):
            subprocess.Popen(["/usr/local/bin/nanoleaf-daemon"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            self.after(450, self.poll_status)

        # --- Header ---
        header = tk.Frame(self, bg=BG_CANVAS)
        header.pack(fill="x", padx=54, pady=(32, 12))

        title_box = tk.Frame(header, bg=BG_CANVAS)
        title_box.pack(side="left")
        tk.Label(title_box, text="NANOLEAF AMBIENT STUDIO", font=("DejaVu Sans", 13, "bold"), fg=AMBER, bg=BG_CANVAS).pack(anchor="w")
        tk.Label(title_box, text="USB HID Lightstrip & Screen Mirror", font=("DejaVu Sans", 28, "bold"), fg=IVORY, bg=BG_CANVAS).pack(anchor="w")

        badges = tk.Frame(header, bg=BG_CANVAS)
        badges.pack(side="right", anchor="center")
        self.usb_badge = PillBadge(badges, text="USB: Checking...", fg=STONE, bg=BG_CARD)
        self.usb_badge.pack(side="left", padx=8)
        self.power_badge = PillBadge(badges, text="Power: --", fg=AMBER, bg=BG_CARD)
        self.power_badge.pack(side="left", padx=8)

        # --- Navigation Hint ---
        tk.Label(
            self,
            text="Up/Down: Select   |   Left/Right: Adjust or Switch Tab   |   OK: Activate   |   Back: Close",
            font=("DejaVu Sans", 14), fg=STONE, bg=BG_CANVAS,
        ).pack(anchor="w", padx=54, pady=(0, 14))

        # --- Main Two-Column Workspace ---
        main = tk.Frame(self, bg=BG_CANVAS)
        main.pack(fill="both", expand=True, padx=54, pady=(0, 32))
        main.columnconfigure(0, weight=42, uniform="cols")
        main.columnconfigure(1, weight=58, uniform="cols")
        main.rowconfigure(0, weight=1)

        # Left Column: Live Screen + 75-LED Virtual Halo Visualizer
        left_card = RoundedCard(main, radius=24, bg_color=BG_CARD, pad_x=24, pad_y=22)
        left_card.grid(row=0, column=0, sticky="nsew", padx=(0, 16))

        tk.Label(left_card.inner, text="LIVE CAPTURE & LED HALO", font=("DejaVu Sans", 13, "bold"), fg=AMBER, bg=BG_CARD).pack(anchor="w")
        self.stats_lbl = tk.Label(left_card.inner, text="30.0 FPS  â€¢  75 LEDs", font=("DejaVu Sans", 15), fg=STONE, bg=BG_CARD)
        self.stats_lbl.pack(anchor="w", pady=(2, 14))

        self.halo_canvas = tk.Canvas(left_card.inner, bg=BG_CARD, highlightthickness=0, bd=0, height=300)
        self.halo_canvas.pack(fill="x", pady=(0, 16))

        # Static Color Swatch Strip
        tk.Label(left_card.inner, text="STATIC COLOR PALETTE (OK ON SWATCH)", font=("DejaVu Sans", 12, "bold"), fg=STONE, bg=BG_CARD).pack(anchor="w", pady=(4, 8))
        self.swatch_canvas = tk.Canvas(left_card.inner, bg=BG_CARD, highlightthickness=0, bd=0, height=58)
        self.swatch_canvas.pack(fill="x", pady=(0, 14))

        self.brownout_lbl = tk.Label(
            left_card.inner,
            text="Adaptive Brownout Guard monitors USB 5V load and prevents white-screen resets.",
            font=("DejaVu Sans", 13), fg=STONE, bg=BG_CARD, wraplength=460, justify="left",
        )
        self.brownout_lbl.pack(anchor="w", pady=(6, 0))

        # Right Column: Tabbed Parameter Deck
        right_card = RoundedCard(main, radius=24, bg_color=BG_CARD, pad_x=24, pad_y=22)
        right_card.grid(row=0, column=1, sticky="nsew", padx=(16, 0))

        self.tab_canvas = tk.Canvas(right_card.inner, bg=BG_CARD, highlightthickness=0, bd=0, height=52)
        self.tab_canvas.pack(fill="x", pady=(0, 14))

        self.rows_frame = tk.Frame(right_card.inner, bg=BG_CARD)
        self.rows_frame.pack(fill="both", expand=True)

        self.bind("<Up>", self.on_up)
        self.bind("<Down>", self.on_down)
        self.bind("<Left>", self.on_left)
        self.bind("<Right>", self.on_right)
        self.bind("<Return>", self.on_enter)
        self.bind("<Prior>", lambda e: self.switch_tab(-1))
        self.bind("<Next>", lambda e: self.switch_tab(1))

        self.poll_status()
        self.after(200, self.build_tab_ui)

    def get_tab_items(self):
        c = self.cfg
        mode = c.get("mode", "mirror")
        if self.tab_idx == 0:
            return [
                {"type": "tab_bar", "label": "Section Tab"},
                {"type": "mode", "id": "mirror", "label": "Mode: Screen Mirror (Live Ambient)", "active": mode == "mirror"},
                {"type": "mode", "id": "static", "label": "Mode: Static Color", "active": mode == "static"},
                {"type": "swatch_row", "label": "Static Color Preset"},
                {"type": "action", "id": "custom_color", "label": "Pick Custom RGB Color..."},
                {"type": "mode", "id": "config_test", "label": "Mode: Test Zone Mapping (R/G/B/Y)", "active": mode == "config_test"},
                {"type": "mode", "id": "chase", "label": "Mode: Green LED Chase", "active": mode == "chase"},
                {"type": "mode", "id": "off", "label": "Mode: Lights Off (Standby)", "active": mode == "off"},
                {"type": "slider", "key": "max_brightness", "label": "Max Total Brightness / Power", "min": 20, "max": 100, "step": 5, "fmt": "{:.0f}%"},
                {"type": "toggle", "key": "adaptive_guard", "label": "Adaptive USB Brownout Guard"},
                {"type": "action", "id": "reset_brownout", "label": "Reset Adaptive Power Ceiling"},
            ]
        elif self.tab_idx == 1:
            return [
                {"type": "tab_bar", "label": "Section Tab"},
                {"type": "slider", "key": "saturation_boost", "label": "Saturation Boost", "min": 0.5, "max": 2.5, "step": 0.1, "fmt": "{:.2f}x"},
                {"type": "slider", "key": "gamma_correction", "label": "Gamma Correction", "min": 0.4, "max": 2.0, "step": 0.05, "fmt": "{:.2f}"},
                {"type": "slider", "key": "min_brightness", "label": "Minimum Ambient Floor", "min": 0, "max": 60, "step": 3, "fmt": "{:.0f}"},
                {"type": "slider", "key": "color_smoothing", "label": "Temporal Smoothing", "min": 0.0, "max": 0.95, "step": 0.05, "fmt": "{:.2f}"},
                {"type": "slider", "key": "rgb_r", "label": "RGB Red Gain", "min": 0, "max": 200, "step": 5, "fmt": "{:.0f}%"},
                {"type": "slider", "key": "rgb_g", "label": "RGB Green Gain", "min": 0, "max": 200, "step": 5, "fmt": "{:.0f}%"},
                {"type": "slider", "key": "rgb_b", "label": "RGB Blue Gain", "min": 0, "max": 200, "step": 5, "fmt": "{:.0f}%"},
                {"type": "slider", "key": "cmy_c", "label": "CMY Cyan Subtract", "min": 0, "max": 100, "step": 5, "fmt": "{:.0f}%"},
                {"type": "slider", "key": "cmy_m", "label": "CMY Magenta Subtract", "min": 0, "max": 100, "step": 5, "fmt": "{:.0f}%"},
                {"type": "slider", "key": "cmy_y", "label": "CMY Yellow Subtract", "min": 0, "max": 100, "step": 5, "fmt": "{:.0f}%"},
            ]
        else:
            return [
                {"type": "tab_bar", "label": "Section Tab"},
                {"type": "toggle", "key": "detect_letterbox", "label": "Suppress LEDs in Detected Letterbox Bars"},
                {"type": "slider", "key": "capture_scale", "label": "Capture Downscale Divisor", "min": 1.0, "max": 4.0, "step": 0.25, "fmt": "{:.2f}x"},
                {"type": "slider", "key": "sample_range_scale", "label": "Edge Sample Radius Scale", "min": 0.25, "max": 3.0, "step": 0.25, "fmt": "{:.2f}x"},
                {"type": "range", "zone": "top", "idx": 0, "label": "Top Zone Start LED (Red)"},
                {"type": "range", "zone": "top", "idx": 1, "label": "Top Zone End LED (Red)"},
                {"type": "range", "zone": "right", "idx": 0, "label": "Right Zone Start LED (Green)"},
                {"type": "range", "zone": "right", "idx": 1, "label": "Right Zone End LED (Green)"},
                {"type": "range", "zone": "bottom", "idx": 0, "label": "Bottom Zone Start LED (Blue)"},
                {"type": "range", "zone": "bottom", "idx": 1, "label": "Bottom Zone End LED (Blue)"},
                {"type": "range", "zone": "left", "idx": 0, "label": "Left Zone Start LED (Yellow)"},
                {"type": "range", "zone": "left", "idx": 1, "label": "Left Zone End LED (Yellow)"},
                {"type": "action", "id": "reset_defaults", "label": "Restore All Factory Defaults"},
                {"type": "action", "id": "close", "label": "Close Studio  (Back)"},
            ]

    def draw_tabs(self):
        c = self.tab_canvas
        c.delete("all")
        w = max(400, c.winfo_width())
        h = 48
        tab_w = (w - 16) / 3.0
        for i, title in enumerate(self.tabs):
            x1 = i * (tab_w + 8)
            x2 = x1 + tab_w
            active = (i == self.tab_idx)
            focused = active and (self.row_idx == 0)
            fill = AMBER if active else BG_ELEVATED
            outline = IVORY if focused else (AMBER if active else BORDER_SUB)
            fg = BG_CANVAS if active else STONE
            draw_rounded_rect(c, x1 + 1, 2, x2 - 1, h - 2, r=16, fill=fill, outline=outline, width=2 if focused else 1)
            c.create_text((x1 + x2) / 2.0, h / 2.0, text=title, fill=fg, font=("DejaVu Sans", 13, "bold"))

    def draw_swatches(self):
        c = self.swatch_canvas
        c.delete("all")
        w = max(360, c.winfo_width())
        n = len(SWATCHES)
        gap = 8
        box_w = (w - gap * (n - 1)) / float(n)
        items = self.get_tab_items()
        row_focused = (self.tab_idx == 0 and self.row_idx < len(items) and items[self.row_idx]["type"] == "swatch_row")
        for i, (_, rgb) in enumerate(SWATCHES):
            x1 = i * (box_w + gap)
            x2 = x1 + box_w
            hex_col = f"#{rgb[0]:02x}{rgb[1]:02x}{rgb[2]:02x}"
            selected = (i == self.swatch_idx)
            outline = IVORY if (row_focused and selected) else (AMBER if selected else BORDER_SUB)
            draw_rounded_rect(c, x1 + 1, 4, x2 - 1, 50, r=14, fill=hex_col, outline=outline, width=3 if selected else 1)

    def draw_halo(self):
        c = self.halo_canvas
        c.delete("all")
        w = max(360, c.winfo_width())
        h = max(240, c.winfo_height())

        pad_x, pad_y = 26, 22
        scr_x1, scr_y1 = pad_x, pad_y
        scr_x2, scr_y2 = w - pad_x, h - pad_y

        # Screen bezel
        draw_rounded_rect(c, scr_x1, scr_y1, scr_x2, scr_y2, r=18, fill="#08080A", outline=BORDER_SUB, width=2)

        if self.preview_photo is not None:
            c.create_image((scr_x1 + scr_x2) / 2.0, (scr_y1 + scr_y2) / 2.0, image=self.preview_photo)
        else:
            mode_txt = self.cfg.get("mode", "mirror").upper()
            c.create_text((scr_x1 + scr_x2) / 2.0, (scr_y1 + scr_y2) / 2.0, text=f"MODE: {mode_txt}", fill=STONE, font=("DejaVu Sans", 16, "bold"))

        # Render live LED dots around screen perimeter using configured ranges
        if not self.live_leds or not self.cfg:
            return

        def plot_edge(rng, edge):
            s, e = rng
            if s == 0 and e == 0 and edge == "bottom":
                return
            step = 1 if s <= e else -1
            idxs = list(range(s, e + step, step))
            if edge == "left":
                idxs.reverse()
            cnt = len(idxs)
            for k, led_i in enumerate(idxs):
                if not (0 <= led_i < len(self.live_leds)):
                    continue
                r, g, b = self.live_leds[led_i]
                col = f"#{r:02x}{g:02x}{b:02x}"
                t = (k + 0.5) / max(1, cnt)
                if edge == "top":
                    px = scr_x1 + t * (scr_x2 - scr_x1)
                    py = scr_y1 - 10
                elif edge == "right":
                    px = scr_x2 + 10
                    py = scr_y1 + t * (scr_y2 - scr_y1)
                elif edge == "bottom":
                    px = scr_x1 + (1.0 - t) * (scr_x2 - scr_x1)
                    py = scr_y2 + 10
                else:
                    px = scr_x1 - 10
                    py = scr_y1 + t * (scr_y2 - scr_y1)
                c.create_oval(px - 5, py - 5, px + 5, py + 5, fill=col, outline="")

        plot_edge(self.cfg.get("top", [20, 54]), "top")
        plot_edge(self.cfg.get("right", [55, 74]), "right")
        plot_edge(self.cfg.get("bottom", [0, 0]), "bottom")
        plot_edge(self.cfg.get("left", [0, 19]), "left")

    def build_tab_ui(self):
        self.draw_tabs()
        self.draw_swatches()
        for w in self.rows_frame.winfo_children():
            w.destroy()

        items = self.get_tab_items()
        if self.row_idx >= len(items):
            self.row_idx = len(items) - 1

        for idx, item in enumerate(items):
            if item["type"] == "tab_bar":
                continue
            focused = (idx == self.row_idx)
            row_bg = BG_FOCUS if focused else BG_ELEVATED
            row_border = AMBER if focused else BORDER_SUB

            card = RoundedCard(
                self.rows_frame, radius=14, bg_color=row_bg, border_color=row_border,
                border_width=2 if focused else 1, pad_x=18, pad_y=8, parent_bg=BG_CARD
            )
            card.pack(fill="x", pady=3)

            tk.Label(
                card.inner, text=item["label"],
                font=("DejaVu Sans", 14, "bold" if focused else "normal"),
                fg=AMBER_SOFT if focused else IVORY, bg=row_bg,
            ).pack(side="left")

            itype = item["type"]
            if itype == "mode":
                badge_txt = "ACTIVE" if item["active"] else "SELECT"
                badge_fg = BG_CANVAS if item["active"] else STONE
                badge_bg = MINT if item["active"] else BG_CARD
                tk.Label(card.inner, text=f"  {badge_txt}  ", font=("DejaVu Sans", 12, "bold"), fg=badge_fg, bg=badge_bg).pack(side="right")

            elif itype == "swatch_row":
                name, rgb = SWATCHES[self.swatch_idx]
                tk.Label(card.inner, text=f"< {name} ({rgb[0]},{rgb[1]},{rgb[2]}) >", font=("DejaVu Sans", 13, "bold"), fg=AMBER, bg=row_bg).pack(side="right")

            elif itype == "toggle":
                val = bool(self.cfg.get(item["key"], True))
                tk.Label(
                    card.inner, text="  ENABLED  " if val else "  DISABLED  ",
                    font=("DejaVu Sans", 12, "bold"),
                    fg=BG_CANVAS if val else STONE,
                    bg=MINT if val else BG_CARD,
                ).pack(side="right")

            elif itype == "slider":
                val = float(self.cfg.get(item["key"], item["min"]))
                ratio = (val - item["min"]) / max(0.001, (item["max"] - item["min"]))
                right_box = tk.Frame(card.inner, bg=row_bg)
                right_box.pack(side="right")
                meter = RoundedMeter(right_box, value=ratio, fill_color=AMBER if focused else STONE, track_color=BG_CARD, parent_bg=row_bg, height=12)
                meter.configure(width=140)
                meter.pack(side="left", padx=(0, 12))
                tk.Label(right_box, text=item["fmt"].format(val), font=("DejaVu Sans", 14, "bold"), fg=IVORY, bg=row_bg, width=7, anchor="e").pack(side="right")

            elif itype == "range":
                z = self.cfg.get(item["zone"], [0, 0])
                val = int(z[item["idx"]])
                tk.Label(card.inner, text=f"<  LED #{val}  >", font=("DejaVu Sans", 14, "bold"), fg=AMBER if focused else IVORY, bg=row_bg).pack(side="right")

            elif itype == "action":
                tk.Label(card.inner, text="OK >", font=("DejaVu Sans", 13, "bold"), fg=AMBER if focused else STONE, bg=row_bg).pack(side="right")

    def send_patch(self, patch):
        self.cfg.update(patch)
        ipc_call({"cmd": "update", "patch": patch})
        self.build_tab_ui()

    def switch_tab(self, delta):
        self.tab_idx = (self.tab_idx + delta) % len(self.tabs)
        self.row_idx = 0
        self.build_tab_ui()

    def on_up(self, _):
        items = self.get_tab_items()
        self.row_idx = (self.row_idx - 1) % len(items)
        self.build_tab_ui()

    def on_down(self, _):
        items = self.get_tab_items()
        self.row_idx = (self.row_idx + 1) % len(items)
        self.build_tab_ui()

    def on_left(self, _):
        items = self.get_tab_items()
        item = items[self.row_idx]
        if item["type"] == "tab_bar":
            self.switch_tab(-1)
        elif item["type"] == "swatch_row":
            self.swatch_idx = (self.swatch_idx - 1) % len(SWATCHES)
            _, rgb = SWATCHES[self.swatch_idx]
            self.send_patch({"mode": "static", "static_color": rgb})
        elif item["type"] == "toggle":
            k = item["key"]
            self.send_patch({k: not bool(self.cfg.get(k, True))})
        elif item["type"] == "slider":
            k = item["key"]
            cur = float(self.cfg.get(k, item["min"]))
            nxt = round(max(item["min"], cur - item["step"]), 2)
            if isinstance(item["step"], int):
                nxt = int(nxt)
            self.send_patch({k: nxt})
        elif item["type"] == "range":
            z = list(self.cfg.get(item["zone"], [0, 0]))
            z[item["idx"]] = max(0, int(z[item["idx"]]) - 1)
            self.send_patch({item["zone"]: z})

    def on_right(self, _):
        items = self.get_tab_items()
        item = items[self.row_idx]
        if item["type"] == "tab_bar":
            self.switch_tab(1)
        elif item["type"] == "swatch_row":
            self.swatch_idx = (self.swatch_idx + 1) % len(SWATCHES)
            _, rgb = SWATCHES[self.swatch_idx]
            self.send_patch({"mode": "static", "static_color": rgb})
        elif item["type"] == "toggle":
            k = item["key"]
            self.send_patch({k: not bool(self.cfg.get(k, True))})
        elif item["type"] == "slider":
            k = item["key"]
            cur = float(self.cfg.get(k, item["min"]))
            nxt = round(min(item["max"], cur + item["step"]), 2)
            if isinstance(item["step"], int):
                nxt = int(nxt)
            self.send_patch({k: nxt})
        elif item["type"] == "range":
            z = list(self.cfg.get(item["zone"], [0, 0]))
            z[item["idx"]] = min(300, int(z[item["idx"]]) + 1)
            self.send_patch({item["zone"]: z})

    def on_enter(self, _):
        items = self.get_tab_items()
        item = items[self.row_idx]
        itype = item["type"]
        if itype == "tab_bar":
            self.switch_tab(1)
        elif itype == "mode":
            self.send_patch({"mode": item["id"]})
        elif itype == "swatch_row":
            _, rgb = SWATCHES[self.swatch_idx]
            self.send_patch({"mode": "static", "static_color": rgb})
        elif itype == "toggle":
            k = item["key"]
            self.send_patch({k: not bool(self.cfg.get(k, True))})
        elif itype == "action":
            aid = item["id"]
            if aid == "custom_color":
                res = colorchooser.askcolor(initialcolor=tuple(self.cfg.get("static_color", [255, 145, 45])))
                if res and res[0]:
                    rgb = [int(v) for v in res[0]]
                    self.send_patch({"mode": "static", "static_color": rgb})
            elif aid == "reset_brownout":
                ipc_call({"cmd": "reset_brownout"})
            elif aid == "reset_defaults":
                ipc_call({"cmd": "reset_defaults"})
            elif aid == "close":
                self.destroy()

    def poll_status(self):
        resp = ipc_call({"cmd": "get_status"})
        if resp.get("ok"):
            first_load = not bool(self.cfg)
            self.cfg = resp.get("config", self.cfg)
            self.live_leds = resp.get("leds", [])
            conn = resp.get("connected", False)
            fps = resp.get("fps", 0.0)
            led_cnt = resp.get("led_count", 75)
            eff_cap = resp.get("effective_cap", 85)
            trips = resp.get("brownout_trips", 0)
            load_pct = resp.get("load_pct", 0.0)

            if conn:
                self.usb_badge.set_badge("USB HID: Connected", fg=BG_CANVAS, bg=MINT, border=MINT)
            else:
                self.usb_badge.set_badge("USB HID: Searching...", fg=BG_CANVAS, bg=CORAL, border=CORAL)

            trip_txt = f" ({trips} guard trips)" if trips else ""
            self.power_badge.set_badge(f"Cap: {eff_cap:.0f}%  â€¢  Load: {load_pct:.0f}%{trip_txt}", fg=AMBER_SOFT, bg=BG_CARD, border=AMBER)
            self.stats_lbl.config(text=f"{fps:.1f} FPS  â€¢  {led_cnt} Active LEDs  â€¢  X11 Fast Capture")

            if os.path.exists(PREVIEW_PATH):
                try:
                    self.preview_photo = tk.PhotoImage(file=PREVIEW_PATH)
                except Exception:
                    try:
                        from PIL import Image, ImageTk
                        im = Image.open(PREVIEW_PATH)
                        self.preview_photo = ImageTk.PhotoImage(im)
                    except Exception:
                        pass

            self.draw_halo()
            if first_load:
                self.build_tab_ui()

        self.after(220, self.poll_status)


if __name__ == "__main__":
    NanoleafStudioApp().mainloop()
PYEOF
chmod +x /usr/local/bin/tv-nanoleaf
