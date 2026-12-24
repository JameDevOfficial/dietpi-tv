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
import math
import os
import socket
import threading
import time
from concurrent.futures import Future, TimeoutError as CommandTimeout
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


def clamp_brightness(value):
    value = float(value)
    if not math.isfinite(value):
        raise ValueError("Brightness must be finite")
    return max(20.0, min(100.0, value))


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
        self.brightness = 85.0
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
            return min(self.brightness, self.adaptive_cap)
        return self.brightness

    @property
    def rgb_bytes(self):
        return self.led_count * 3

    def update_led_count(self, count):
        self.led_count = max(1, int(count))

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

    def send_rgb(self, rgb):
        # Set brightness even for frames whose load never reaches the USB cap.
        rgb = bytes(int(min(value, 230) * self.brightness / 100.0) for value in rgb)
        full_load = self.rgb_bytes * 255.0
        total = sum(rgb)
        max_total = full_load * self.adaptive_cap / 100.0
        if self.adaptive_guard and total > max_total:
            rgb = bytes(int(value * max_total / total) for value in rgb)
        self.last_load_ratio = sum(rgb) / full_load

        swapped = bytearray()
        for i in range(0, len(rgb), 3):
            r, g, b = rgb[i:i + 3]
            swapped.extend((g, r, b))  # GRB order

        message = self.make_rgb_message(bytes(swapped))
        packets = self.fragment(message)

        with self.lock:
            if not self.ensure_open():
                return rgb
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
                    break
        return rgb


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
        try:
            cfg["max_brightness"] = clamp_brightness(cfg["max_brightness"])
        except (TypeError, ValueError):
            cfg["max_brightness"] = DEFAULT_CONFIG["max_brightness"]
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
        self.device.brightness = clamp_brightness(self.cfg["max_brightness"])
        self.device.set_adaptive_guard(self.cfg.get("adaptive_guard", True))
        self.sampler.apply_config(self.cfg)

    def control_state(self):
        return {
            "ok": True,
            "connected": self.device.is_connected,
            "effective_cap": round(self.device.effective_brightness_limit, 1),
            "config": self.cfg.copy(),
        }

    def apply_command(self, cmd, request):
        if cmd == "reset_brownout":
            self.device.reset_adaptive_cap()
            return self.control_state()

        updated = self.cfg.copy()
        if cmd == "update":
            updated.update(request.get("patch", {}))
        elif cmd == "adjust_brightness":
            updated["max_brightness"] += float(request["step"])
        elif cmd == "toggle_lights":
            updated["mode"] = updated.get("resume_mode", "mirror") if updated["mode"] == "off" else "off"
        elif cmd == "reset_defaults":
            updated = json.loads(json.dumps(DEFAULT_CONFIG))

        updated["max_brightness"] = clamp_brightness(updated["max_brightness"])
        if updated["mode"] == "off" and self.cfg["mode"] != "off":
            updated["resume_mode"] = self.cfg["mode"]
        if updated != self.cfg or cmd == "reset_defaults":
            previous = self.cfg
            previous_cap = self.device.adaptive_cap
            self.cfg = updated
            try:
                self.apply_config_to_workers()
                self.save_config()
            except Exception:
                self.cfg = previous
                self.apply_config_to_workers()
                self.device.adaptive_cap = previous_cap
                raise
        if cmd == "reset_defaults":
            self.device.reset_adaptive_cap()
        return self.control_state()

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
                rgb = self.last_led_rgb
                resp = {
                    **self.control_state(),
                    "last_error": self.device.last_error,
                    "fps": round(self.sampler.measured_fps, 1),
                    "adaptive_cap": round(self.device.adaptive_cap, 1),
                    "brownout_trips": self.device.brownout_trips,
                    "load_pct": round(self.device.last_load_ratio * 100.0, 1),
                    "led_count": self.led_count,
                    "leds": [list(rgb[i:i + 3]) for i in range(0, len(rgb), 3)],
                }
            elif cmd in ("update", "adjust_brightness", "toggle_lights", "reset_brownout", "reset_defaults"):
                result = Future()
                self.cmd_queue.put((cmd, req, result))
                try:
                    resp = result.result(timeout=0.45)
                except CommandTimeout:
                    result.cancel()
                    resp = {"ok": False, "error": "Lighting command timed out"}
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
                    cmd, request, result = self.cmd_queue.get_nowait()
                except Empty:
                    break
                if result.set_running_or_notify_cancel():
                    try:
                        result.set_result(self.apply_command(cmd, request))
                    except Exception as e:
                        result.set_exception(e)

            now = monotonic()
            mode = self.cfg.get("mode", "mirror")

            if mode == "off":
                rgb = bytes([0] * (self.led_count * 3))
                self.last_led_rgb = self.device.send_rgb(rgb)
                time.sleep(0.08)

            elif mode == "static":
                col = tuple(int(max(0, min(255, c))) for c in self.cfg.get("static_color", [255, 145, 45]))
                rgb = self.apply_color_tones(bytes(col) * self.led_count)
                self.last_led_rgb = self.device.send_rgb(rgb)
                time.sleep(0.05)

            elif mode == "config_test":
                rgb = self.generate_mapping_test_colors()
                self.last_led_rgb = self.device.send_rgb(rgb)
                time.sleep(0.05)

            elif mode == "chase":
                if now >= next_frame:
                    rgb = self.generate_chase_color()
                    self.last_led_rgb = self.device.send_rgb(rgb)
                    self.chase_index = (self.chase_index + 1) % self.led_count
                    next_frame = now + 0.08

            else:  # mirror
                if now >= next_frame:
                    rgb = self.apply_color_tones(self.sampler.capture())
                    self.last_led_rgb = self.device.send_rgb(rgb)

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
import stat
import struct
import subprocess
import sys
import tkinter as tk
from collections import deque
from collections.abc import Callable
from concurrent.futures import ThreadPoolExecutor
from functools import partial
from time import monotonic, time
from typing import NamedTuple

from PIL import Image, ImageTk

sys.path.insert(0, "/usr/local/lib")
from tv_surface import DIM, INK, SURFACE, Deck

RUNTIME_DIR = os.environ.get("XDG_RUNTIME_DIR") or f"/run/user/{os.getuid()}"
if not os.path.isdir(RUNTIME_DIR) or not os.access(RUNTIME_DIR, os.W_OK):
    RUNTIME_DIR = "/tmp"
SOCK_PATH = os.path.join(RUNTIME_DIR, "nanoleaf.sock")
PREVIEW_PATH = "/dev/shm/nanoleaf-preview.jpg"
DAEMON = "/usr/local/bin/nanoleaf-daemon"

MODES = {
    "mirror": ("Screen mirror", "Match the colors along the edges of the TV picture."),
    "static": ("Static color", "Use the last selected preset or custom color."),
    "config_test": ("Zone mapping test", "Top red, right green, bottom blue, left yellow."),
    "chase": ("Green LED chase", "Light one LED at a time to check strip order."),
    "off": ("Lights off", "Put the lightstrip in standby."),
}
SWATCHES = (
    ("Warm Candle", (255, 138, 36)),
    ("Cinema 6500K", (255, 244, 228)),
    ("Sunset Amber", (255, 92, 24)),
    ("Crimson Glow", (235, 32, 52)),
    ("Forest Sage", (34, 211, 130)),
    ("Lagoon Cyan", (20, 210, 235)),
    ("Deep Cobalt", (45, 105, 255)),
    ("Royal Violet", (168, 85, 247)),
    ("Pure White", (255, 255, 255)),
)
ZONE_COLORS = {"top": "red", "right": "green", "bottom": "blue", "left": "yellow"}
TITLES = {
    "home": "Nanoleaf LEDs",
    "mode": "Lighting mode",
    "power": "USB power",
    "color": "Color & tone",
    "palette": "Color presets",
    "custom": "Custom RGB",
    "balance": "RGB & CMY",
    "capture": "Screen capture",
    "zones": "LED zones",
    "preview": "Live preview",
    "reset": "Restore defaults?",
}


def ipc_call(payload):
    try:
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as conn:
            conn.settimeout(0.6)
            conn.connect(SOCK_PATH)
            # The daemon also supports a /tmp fallback. Verify the peer before
            # sending any settings when another account can create that path.
            credentials = conn.getsockopt(socket.SOL_SOCKET, socket.SO_PEERCRED, struct.calcsize("3i"))
            _, uid, _ = struct.unpack("3i", credentials)
            if uid != os.getuid():
                return {"error": "The lighting socket belongs to another account."}
            conn.sendall((json.dumps(payload) + "\n").encode("utf-8"))
            with conn.makefile("rb") as stream:
                line = stream.readline(65537)
                if len(line) > 65536:
                    return {"error": "The lighting service sent an invalid response."}
                data = json.loads(line)
    except (FileNotFoundError, ConnectionRefusedError):
        return {"missing": True, "error": "Lighting service is offline."}
    except (OSError, ValueError):
        return {"error": "The lighting service did not respond."}
    if not isinstance(data, dict) or data.get("ok") is not True:
        return {"error": "The lighting service rejected the request."}
    return data


class LightingService:
    def __init__(self):
        self.process = None

    def status(self, start_if_missing=False):
        status = ipc_call({"cmd": "get_status"})
        if status.get("missing") and start_if_missing:
            if self.process is None or self.process.poll() is not None:
                try:
                    self.process = subprocess.Popen(
                        [DAEMON], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                        start_new_session=True,
                    )
                except OSError:
                    return {"error": "Could not start the lighting service."}
            return {"missing": True, "error": "Waiting for the lighting service…"}
        if status.get("ok") and not isinstance(status.get("config"), dict):
            return {"error": "The lighting service sent an invalid status."}
        return status


def rgb_hex(color):
    return "#{:02x}{:02x}{:02x}".format(*color)


def load_preview():
    try:
        fd = os.open(PREVIEW_PATH, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
        with os.fdopen(fd, "rb") as preview:
            info = os.fstat(preview.fileno())
            if (not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid()
                    or info.st_size > 128 * 1024 or time() - info.st_mtime > 3):
                return None
            with Image.open(preview, formats=("JPEG",)) as image:
                if image.size == (384, 216):
                    return image.copy()
    except (OSError, ValueError, Image.DecompressionBombError):
        pass
    return None


class StudioDeck(Deck):
    def __init__(self, parent):
        self.color = None
        self.preview = None
        super().__init__(parent, TITLES["home"])

    def paint(self, event=None):
        super().paint(event)
        if not self.rows or min(self.winfo_width(), self.winfo_height()) < 100:
            return
        if self.preview:
            self.draw_preview(*self.preview)
        elif self.color:
            w, h = self.winfo_width(), self.winfo_height()
            self.create_rectangle(w * .061, h * .72, w * .28, h * .82,
                                  fill=rgb_hex(self.color), outline=DIM, tags="color_sample")

    def draw_preview(self, config, leds):
        w, h = self.winfo_width(), self.winfo_height()
        width = min(w * .30, h * .22 * 16 / 9)
        left, top = w * .069, h * .69
        right, bottom = left + width, top + width * 9 / 16
        self.create_rectangle(left, top, right, bottom, fill=INK, outline=DIM)
        image = load_preview() if config.get("mode") == "mirror" else None
        if image is not None:
            image.thumbnail((round(width), round(bottom - top)), Image.Resampling.BILINEAR)
            self.photo = ImageTk.PhotoImage(image, master=self)
            self.create_image((left + right) / 2, (top + bottom) / 2, image=self.photo, tags="capture")
        else:
            self.photo = None
            message = "Waiting for capture" if config.get("mode") == "mirror" else "LED output"
            self.create_text((left + right) / 2, (top + bottom) / 2, fill=DIM, text=message,
                             font=("DejaVu Sans", -max(12, round(h * .019))))

        gap = max(3, h * .007)
        for zone in ZONE_COLORS:
            start, end = config.get(zone, (0, 0))
            if zone == "bottom" and start == end == 0:
                continue
            step = 1 if start <= end else -1
            indices = range(start, end + step, step)
            for position, led in enumerate(indices):
                if not 0 <= led < len(leds):
                    continue
                fraction = (position + .5) / len(indices)
                if zone in ("bottom", "left"):
                    fraction = 1 - fraction
                x, y = {
                    "top": (left + width * fraction, top - gap),
                    "right": (right + gap, top + (bottom - top) * fraction),
                    "bottom": (left + width * fraction, bottom + gap),
                    "left": (left - gap, top + (bottom - top) * fraction),
                }[zone]
                radius = min(gap * .45, (width if zone in ("top", "bottom") else bottom - top)
                             / (2 * len(indices)))
                fill = rgb_hex(leds[led]) if any(leds[led]) else SURFACE
                self.create_oval(x - radius, y - radius, x + radius, y + radius,
                                 fill=fill, outline="", tags="led_halo")


class Row(NamedTuple):
    label: str
    value: str = ""
    detail: str = ""
    action: Callable[[], object] | None = None
    adjust: Callable[[int], None] | None = None
    meter: float | None = None
    color: tuple[int, int, int] | None = None


class NanoleafStudioApp(tk.Tk):
    def __init__(self):
        super().__init__()
        self.title("Nanoleaf Ambient Studio")
        self.attributes("-fullscreen", True)
        self.deck = StudioDeck(self)
        self.service = LightingService()
        self.worker = ThreadPoolExecutor(max_workers=1, thread_name_prefix="nanoleaf")
        self.page, self.index = "home", 0
        self.parents = []
        self.custom = [255, 145, 45]
        self.cfg = {}
        self.status = {}
        self.notice = ""
        self.status_message = "Checking the lighting service…"
        self.start_error = ""
        self.pending_status = self.worker.submit(self.service.status, True)
        self.start_requested = True
        self.pending_change = None
        self.brightness_steps = deque()
        self.command = {}
        self.next_poll = 0.0
        self.tick_id = None
        self.protocol("WM_DELETE_WINDOW", self.destroy)
        for key, step in (("Up", -1), ("Down", 1), ("Prior", -1), ("Next", 1)):
            self.bind(f"<{key}>", partial(self.move, step))
        for key, step in (("Left", -1), ("Right", 1)):
            self.bind(f"<{key}>", partial(self.adjust, step))
        for key in ("Return", "KP_Enter", "space"):
            self.bind(f"<{key}>", self.activate)
        for key in ("Escape", "BackSpace"):
            self.bind(f"<{key}>", self.back)
        self.bind("<Alt-F4>", lambda event: self.destroy())
        self.deck.focus_set()
        self.render()
        self.tick()

    def destroy(self):
        if self.tick_id is not None:
            self.after_cancel(self.tick_id)
        self.worker.shutdown(wait=False, cancel_futures=True)
        super().destroy()

    def open_page(self, page):
        self.parents.append((self.page, self.index))
        self.page, self.index = page, 0
        self.notice = ""
        if page == "custom":
            self.custom = list(self.cfg.get("static_color", (255, 145, 45)))
        self.render()

    def back(self, event=None):
        if self.parents:
            self.page, self.index = self.parents.pop()
            self.notice = ""
            self.render()
        else:
            self.destroy()
        return "break"

    def move(self, step, event=None):
        self.index = (self.index + step) % len(self.rows)
        self.notice = ""
        self.render()
        return "break"

    def adjust(self, step, event=None):
        adjust = self.rows[self.index].adjust
        if adjust:
            adjust(step)
        return "break"

    def activate(self, event=None):
        action = self.rows[self.index].action
        if action:
            action()
        return "break"

    def link(self, page, detail, value="›"):
        return Row(TITLES[page], value, detail, partial(self.open_page, page))

    def send(self, command, **payload):
        if self.pending_change is not None:
            return
        if not self.cfg or not self.status.get("ok"):
            self.notice = "Waiting for the lighting service. Try again once it connects."
        else:
            self.notice = ""
            self.command = {"cmd": command, **payload}
            self.pending_change = self.worker.submit(ipc_call, self.command)
        self.render()

    def set_config(self, **patch):
        self.send("update", patch=patch)

    def adjust_brightness(self, step):
        if self.pending_change is not None:
            self.brightness_steps.append(step)
        else:
            self.send("adjust_brightness", step=step)

    def set_color(self, color):
        self.set_config(mode="static", static_color=list(color))

    def set_custom_channel(self, channel, step):
        self.custom[channel] = max(0, min(255, self.custom[channel] + step))
        self.notice = ""
        self.render()

    def slider(self, key, label, low, high, step, fmt, detail=""):
        if key not in self.cfg:
            return Row(label, "—", detail)
        value = self.cfg[key]

        def adjust(direction):
            if key == "max_brightness":
                self.adjust_brightness(direction * step)
                return
            updated = round(max(low, min(high, value + direction * step)), 2)
            if updated != value:
                self.set_config(**{key: updated})

        return Row(label, fmt.format(value), detail, adjust=adjust, meter=(value - low) / (high - low))

    def toggle(self, key, label, detail):
        if key not in self.cfg:
            return Row(label, "—", detail)
        value = self.cfg[key]
        action = partial(self.set_config, **{key: not value})
        return Row(label, "On" if value else "Off", detail, action, lambda step: action())

    def zone_row(self, zone, endpoint):
        label = f"{zone.title()} {'start' if endpoint == 0 else 'end'}"
        detail = f"{zone.title()} edge · {ZONE_COLORS[zone]} in the mapping test."
        if zone == "bottom":
            detail += "\nSet both ends to 0 to disable this edge."
        if zone not in self.cfg:
            return Row(label, "—", detail)
        indices = self.cfg[zone]

        def adjust(step):
            updated = list(indices)
            updated[endpoint] = max(0, min(300, indices[endpoint] + step))
            if updated != indices:
                self.set_config(**{zone: updated})

        return Row(label, f"LED {indices[endpoint]}", detail, adjust=adjust)

    def retry(self):
        if self.pending_change is None and not self.start_requested:
            self.start_requested = True
            self.pending_status = self.worker.submit(self.service.status, True)
            self.notice = "Checking USB and the lighting service…"
            self.render()

    def page_rows(self):
        mode = self.cfg.get("mode")
        if self.page == "home":
            brightness = self.cfg.get("max_brightness")
            return [
                self.link("mode", "Choose screen mirroring, static light, test patterns, or standby.",
                          MODES.get(mode, ("—",))[0]),
                self.link("power", "Adjust brightness and protect against USB power drops.",
                          f"{brightness:.0f}%" if brightness is not None else "—"),
                self.link("color", "Choose a preset, mix a color, or tune screen mirroring."),
                self.link("capture", "Tune screen sampling, letterbox detection, and LED zones."),
                self.link("preview", "See the screen capture, LED halo, and USB status."),
                Row("Close studio", action=self.destroy),
            ]
        if self.page == "mode":
            return [Row(label, "Active" if mode == key else "", detail,
                        partial(self.set_config, mode=key)) for key, (label, detail) in MODES.items()]
        if self.page == "power":
            detail = "Adjust the lightstrip’s output in all lighting modes."
            cap = self.status.get("effective_cap", 100)
            if mode == "off":
                detail = "Save the brightness to use when the lights turn on."
            elif cap < self.cfg.get("max_brightness", 0):
                detail += f" The USB power guard limits total output to {cap:g}%."
            return [
                self.slider("max_brightness", "Brightness", 20, 100, 5, "{:.0f}%", detail),
                self.toggle("adaptive_guard", "Adaptive power guard",
                            "Reduce the power ceiling if the strip disconnects under heavy load."),
                Row("Reset adaptive ceiling", detail="Clear the current guard limit and trip count.",
                    action=partial(self.send, "reset_brownout")),
            ]
        if self.page == "color":
            return [
                self.link("palette", "Pick a preset to switch the lightstrip to static mode."),
                self.link("custom", "Adjust red, green, and blue using the remote."),
                self.slider("saturation_boost", "Saturation boost", .5, 2.5, .1, "{:.2f}×",
                            "Make mirrored colors more or less vivid."),
                self.slider("gamma_correction", "Gamma correction", .4, 2, .05, "{:.2f}",
                            "Adjust the balance between dark and bright mirrored colors."),
                self.slider("min_brightness", "Minimum ambient light", 0, 60, 3, "{:.0f}",
                            "Set the minimum output for non-black parts of the picture."),
                self.slider("color_smoothing", "Color smoothing", 0, .95, .05, "{:.2f}",
                            "Lower values blend changes more slowly; higher values react faster."),
                self.link("balance", "Fine-tune individual color channels in mirror and static modes."),
            ]
        if self.page == "palette":
            active = tuple(self.cfg.get("static_color", ())) if mode == "static" else ()
            return [Row(name, "Active" if color == active else "", "OK applies this static color.",
                        partial(self.set_color, color), color=color) for name, color in SWATCHES]
        if self.page == "custom":
            rows = [
                Row(label, str(self.custom[channel]), "Adjust the channel, then select Apply color.",
                    adjust=partial(self.set_custom_channel, channel), meter=self.custom[channel] / 255,
                    color=tuple(self.custom))
                for channel, label in enumerate(("Red", "Green", "Blue"))
            ]
            return rows + [Row("Apply color", rgb_hex(self.custom), "Save this color and switch to static mode.",
                               lambda: self.set_color(self.custom), color=tuple(self.custom))]
        if self.page == "balance":
            return [
                self.slider(key, label, 0, maximum, 5, "{:.0f}%")
                for key, label, maximum in (
                    ("rgb_r", "Red gain", 200), ("rgb_g", "Green gain", 200), ("rgb_b", "Blue gain", 200),
                    ("cmy_c", "Cyan subtract", 100), ("cmy_m", "Magenta subtract", 100),
                    ("cmy_y", "Yellow subtract", 100),
                )
            ]
        if self.page == "capture":
            return [
                self.toggle("detect_letterbox", "Detect letterbox bars",
                            "Suppress LEDs for edges covered by detected black bars."),
                self.slider("capture_scale", "Capture downscale", 1, 4, .25, "{:.2f}×",
                            "Use a larger divisor to reduce the screen capture workload."),
                self.slider("sample_range_scale", "Sample radius", .25, 3, .25, "{:.2f}×",
                            "Set how widely each LED samples the nearby screen edge."),
                self.link("zones", "Map the first and last LED for each screen edge."),
                self.link("reset", "Review before restoring all lighting settings."),
            ]
        if self.page == "zones":
            return [self.zone_row(zone, end) for zone in ZONE_COLORS for end in (0, 1)]
        if self.page == "preview":
            status = self.status
            connected = "Connected" if status.get("connected") else "Searching" if status.get("ok") else "—"
            return [
                Row("USB lightstrip", connected, self.status_message),
                Row("Screen capture", f"{status['fps']:.1f} fps" if "fps" in status else "—",
                    "Live screen capture is available in Screen mirror mode."),
                Row("Mapped LEDs", str(status.get("led_count", "—")), "The halo shows the LED output."),
                Row("Power ceiling", f"{status['effective_cap']:.0f}%" if "effective_cap" in status else "—",
                    "Current output limit, including any reduction from the adaptive guard."),
                Row("USB load", f"{status['load_pct']:.0f}%" if "load_pct" in status else "—",
                    "Estimated load as a share of the strip’s maximum output."),
                Row("Power guard trips", str(status.get("brownout_trips", "—")),
                    "Disconnects under load since the last adaptive ceiling reset."),
                Row("Check connection", "↻", "Check the USB strip and start the lighting service if needed.",
                    self.retry),
            ]
        return [
            Row("Keep settings", detail="Back returns without changing anything.", action=self.back),
            Row("Restore defaults", detail="Replace all lighting settings and clear the adaptive ceiling.",
                action=partial(self.send, "reset_defaults")),
        ]

    def render(self):
        self.rows = self.page_rows()
        row = self.rows[self.index]
        heading = row.label if self.page != "preview" else "Capture & LED output"
        detail = row.detail
        if self.notice:
            detail = f"{self.notice}\n\n{detail}" if self.page != "preview" else self.notice
        elif self.page == "home" or (self.page != "preview" and not self.status.get("ok")):
            detail = f"{self.status_message}\n\n{detail}"
        back_hint = "Close" if self.page == "home" else "Go back"
        control = "← →  Adjust" if row.adjust else "OK  Select" if row.action else ""
        if row.adjust and row.action:
            control += "     OK  Toggle"
        self.deck.title = TITLES[self.page]
        self.deck.color = row.color
        self.deck.preview = (self.cfg, self.status.get("leds", [])) if self.page == "preview" and self.cfg else None
        self.deck.show([(item.label, item.value, item.meter) for item in self.rows],
                       self.index, heading, detail,
                       f"↑ ↓  Browse     {control}     Back  {back_hint}")

    def tick(self):
        repaint = False
        if self.pending_status is not None and self.pending_status.done():
            status = self.pending_status.result()
            self.pending_status = None
            self.next_poll = monotonic() + .30
            repaint = self.status != status or self.start_requested or self.page == "preview"
            self.status = status
            if status.get("ok"):
                self.start_error = ""
                self.cfg = status["config"].copy()
                self.status_message = ("USB lightstrip connected." if status.get("connected")
                                       else "Searching for USB lightstrip. Check its USB connection.")
                if self.notice == "Checking USB and the lighting service…":
                    self.notice = ""
            else:
                if self.start_requested:
                    self.start_error = "" if status.get("missing") else status["error"]
                self.status_message = self.start_error or status["error"]
                if self.notice == "Checking USB and the lighting service…":
                    self.notice = ""
            self.start_requested = False
        if self.pending_change is not None and self.pending_change.done():
            result = self.pending_change.result()
            self.pending_change = None
            self.next_poll = monotonic() + .30
            repaint = True
            if result.get("ok"):
                command = self.command["cmd"]
                if "config" in result:
                    self.cfg = result["config"].copy()
                    self.status.update(config=result["config"], effective_cap=result["effective_cap"])
                elif command == "update":
                    self.cfg.update(self.command["patch"])
                if command == "reset_defaults":
                    self.cfg.clear()
                    if self.page == "reset":
                        self.back()
                    self.notice = "Default settings requested."
                elif command == "reset_brownout":
                    self.notice = "Adaptive ceiling reset requested."
                if self.brightness_steps:
                    self.adjust_brightness(self.brightness_steps.popleft())
            else:
                self.brightness_steps.clear()
                self.notice = result["error"]
        if repaint:
            self.render()
        if self.pending_status is None and self.pending_change is None and monotonic() >= self.next_poll:
            self.pending_status = self.worker.submit(self.service.status)
        self.tick_id = self.after(30, self.tick)


if __name__ == "__main__":
    NanoleafStudioApp().mainloop()
PYEOF
chmod +x /usr/local/bin/tv-nanoleaf
