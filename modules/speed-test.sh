# --- TV session network speed test (/usr/local/bin/tv-speed-test) ---
cat > /usr/local/bin/tv-speed-test <<'PYEOF'
#!/usr/bin/env python3
import subprocess
import queue
import threading
import tkinter as tk

import sys
sys.path.insert(0, "/usr/local/lib")
from tv_surface import Deck

BASE = "https://speed.cloudflare.com"
DOWNLOAD_BYTES = 10_000_000
UPLOAD_BYTES = 2_000_000
FORMAT = "%{time_pretransfer} %{time_starttransfer} %{size_download} %{size_upload} %{time_total}"


def transfer(args, timeout, payload=None, process_changed=None, cancelled=None):
    command = ["curl", "-fsS", "-o", "/dev/null", "--connect-timeout", "5",
               "--max-time", str(timeout), *args, "-w", FORMAT]
    process = None
    try:
        process = subprocess.Popen(command, stdin=subprocess.PIPE if payload is not None else subprocess.DEVNULL,
                                   stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
        if process_changed:
            process_changed(process)
        stdout, _ = process.communicate(payload, timeout=timeout + 2)
        if process.returncode or (cancelled and cancelled()):
            return None
        pre, start, down_size, up_size, total = stdout.decode("ascii").strip().split()[-5:]
        return float(pre), float(start), int(down_size), int(up_size), float(total)
    except (OSError, ValueError, UnicodeError, subprocess.SubprocessError):
        if process and process.poll() is None:
            process.kill()
            process.wait()
        return None
    finally:
        if process_changed:
            process_changed(None)


def speed(result, direction):
    if not result:
        return "Unavailable"
    size = result[2] if direction == "down" else result[3]
    transfer_start = result[1] if direction == "down" else result[0]
    duration = max(0.001, result[4] - transfer_start)
    if size <= 0:
        return "Unavailable"
    return f"{size * 8 / duration / 1_000_000:.1f} Mbps"


class SpeedTest(tk.Tk):
    def __init__(self):
        super().__init__()
        self.title("Internet Speed Test")
        self.attributes("-fullscreen", True)
        self.protocol("WM_DELETE_WINDOW", self.back)
        self.deck = Deck(self, "Speed Test")
        self.mode = "ready"
        self.bind("<Return>", self.select)
        self.bind("<KP_Enter>", self.select)
        self.bind("<Escape>", self.back)
        self.bind("<Alt-F4>", self.back)
        self.render()

    def render(self):
        if self.mode == "ready":
            rows, title, detail = [("Run speed test", "Measures this connection")], "Internet Speed Test", \
                "Uses Cloudflare. Transfer limits: 10 MB download and 2 MB upload."
        elif self.mode == "running":
            rows, title, detail = [("HTTP latency", self.latency), ("Download", self.download),
                                   ("Upload", self.upload)], "Testing connection…", self.stage
        else:
            rows, title, detail = [("HTTP latency", self.latency), ("Download", self.download),
                                   ("Upload", self.upload), ("Run again", "Select to start")], "Speed Test Results", self.message
        self.deck.show(rows, 0 if self.mode != "done" else 3, title, detail,
                       "OK   Run / Run again      Back   Close")

    def select(self, _event):
        if self.mode != "running":
            self.start()
        return "break"

    def start(self):
        self.mode = "running"
        self.latency = self.download = self.upload = "Measuring…"
        self.stage = "Checking latency…"
        self.render()
        self.results = queue.Queue()
        self.cancelled = threading.Event()
        self.process_lock = threading.Lock()
        self.active_process = None
        threading.Thread(target=self.worker, daemon=True).start()
        self.after(100, self.poll)

    def worker(self):
        ping = transfer([f"{BASE}/__down?bytes=0"], 8,
                        process_changed=self.set_process, cancelled=self.cancelled.is_set)
        if self.cancelled.is_set():
            return
        self.results.put(("latency", f"{ping[1] * 1000:.0f} ms" if ping else "Unavailable",
                          "Measuring download…"))
        down = transfer([f"{BASE}/__down?bytes={DOWNLOAD_BYTES}",
                         "--max-filesize", str(DOWNLOAD_BYTES)],
                        25, process_changed=self.set_process, cancelled=self.cancelled.is_set)
        if self.cancelled.is_set():
            return
        self.results.put(("download", speed(down, "down"), "Measuring upload…"))
        up = transfer(["-H", "content-type: application/octet-stream", "--data-binary", "@-",
                       f"{BASE}/__up"], 25, b"\0" * UPLOAD_BYTES,
                      self.set_process, self.cancelled.is_set)
        if not self.cancelled.is_set():
            self.results.put(("complete", speed(up, "up"), ""))

    def set_process(self, process):
        with self.process_lock:
            self.active_process = process
            if process and self.cancelled.is_set() and process.poll() is None:
                process.terminate()

    def poll(self):
        complete = False
        while True:
            try:
                kind, value, stage = self.results.get_nowait()
            except queue.Empty:
                break
            if kind == "latency":
                self.latency, self.stage = value, stage
            elif kind == "download":
                self.download, self.stage = value, stage
            else:
                self.upload = value
                complete = True
        if complete:
            self.message = "Some measurements failed; connection may be offline or the test timed out." \
                if "Unavailable" in (self.latency, self.download, self.upload) else \
                "Approximate results; Wi-Fi and server load affect measurements."
            self.mode = "done"
        self.render()
        if not complete:
            self.after(100, self.poll)

    def back(self, _event=None):
        if self.mode == "running":
            self.cancelled.set()
            with self.process_lock:
                process = self.active_process
                if process and process.poll() is None:
                    process.terminate()
        self.destroy()
        return "break"


if __name__ == "__main__":
    SpeedTest().mainloop()
PYEOF
chmod 755 /usr/local/bin/tv-speed-test
