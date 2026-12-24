# --- 9. Configure Native Wi-Fi Helper & Redesigned 10-Foot Options Screens ---
log "Installing Wi-Fi manager, System Info, and Audio/UI screens..."

# Remove any legacy competing ifupdown wlan0 block if present
if [[ -f /etc/network/interfaces ]]; then
    sed -i '/# Wi-Fi (managed via TV Options/,+3d' /etc/network/interfaces
fi

if [[ ! -f /etc/wpa_supplicant/wpa_supplicant.conf ]]; then
    mkdir -p /etc/wpa_supplicant
    (umask 077; cat > /etc/wpa_supplicant/wpa_supplicant.conf << 'EOF'
ctrl_interface=DIR=/var/run/wpa_supplicant GROUP=netdev
update_config=1
country=AT
EOF
    )
fi

# Ignore a stale Ethernet route when the cable is pulled. systemd applies
# per-interface sysctl settings again when the device appears.
cat > /etc/sysctl.d/90-tv-eth0-linkdown.conf <<'EOF'
-net.ipv4.conf.eth0.ignore_routes_with_linkdown = 1
EOF

# Only change startup semantics for ifupdown's eth0 DHCP hotplug service.
ifup_eth0_start=$(systemctl show ifup@eth0.service --property=ExecStart --value 2>/dev/null || true)
if command -v dhclient >/dev/null && command -v ifquery >/dev/null \
    && [[ "$ifup_eth0_start" == *"ifup --allow=hotplug eth0 ;"* ]] \
    && [[ "$(systemctl show ifup@eth0.service --property=Type --value 2>/dev/null)" =~ ^(oneshot|exec)$ ]] \
    && ifquery --list --allow=hotplug 2>/dev/null | grep -Fxq eth0 \
    && awk '$1 == "iface" && $2 == "eth0" && $3 == "inet" && $4 == "dhcp" { found = 1 }
            END { exit !found }' /etc/network/interfaces.d/eth0.conf 2>/dev/null; then
    install -d /etc/systemd/system/ifup@eth0.service.d
    cat > /etc/systemd/system/ifup@eth0.service.d/tv-nonblocking.conf <<'EOF'
[Service]
Type=exec
EOF
else
    rm -f /etc/systemd/system/ifup@eth0.service.d/tv-nonblocking.conf
fi
unset ifup_eth0_start

cat > /usr/local/sbin/tv-wifi-apply << 'PYEOF'
#!/usr/bin/python3
import fcntl
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import time


WPA_CONF = Path("/etc/wpa_supplicant/wpa_supplicant.conf")
LOCK = Path("/run/tv-wifi-apply.lock")
IP = "/usr/sbin/ip"
WPA_CLI = ("/usr/sbin/wpa_cli", "-i", "wlan0")


class WifiError(Exception):
    pass


def build_config(payload, previous):
    try:
        values = json.loads(payload)
        if not isinstance(values, list):
            raise ValueError
        ssid_hex, password = values
        if not isinstance(ssid_hex, str) or not re.fullmatch(r"(?:[a-fA-F0-9]{2}){1,32}", ssid_hex):
            raise ValueError
        ssid = bytes.fromhex(ssid_hex)
        password = password.encode("utf-8")
    except (ValueError, AttributeError, TypeError):
        raise WifiError("Invalid Wi-Fi credentials.") from None

    country = re.search(rb"(?m)^[ \t]*country[ \t]*=[ \t]*([A-Z]{2}|00)[ \t]*(?:#.*)?$", previous)
    country = country[1].decode("ascii") if country else "AT"
    if not password:
        security = "key_mgmt=NONE"
    elif re.fullmatch(rb"[0-9A-Fa-f]{64}", password):
        security = f"psk={password.decode('ascii')}"
    elif 8 <= len(password) <= 63 and all(32 <= byte <= 126 for byte in password):
        key = hashlib.pbkdf2_hmac("sha1", password, ssid, 4096, dklen=32).hex()
        security = f"psk={key}"
    else:
        raise WifiError("Enter 8–63 printable ASCII characters or a 64-digit hex key.")
    return (
        "ctrl_interface=DIR=/run/wpa_supplicant GROUP=netdev\n"
        f"update_config=1\ncountry={country}\n\n"
        f"network={{\n    ssid={ssid.hex()}\n    scan_ssid=1\n    {security}\n}}\n"
    ).encode("ascii")


def save_config(config):
    with tempfile.NamedTemporaryFile(dir=WPA_CONF.parent, prefix=".tv-wifi-", delete=False) as handle:
        temporary = Path(handle.name)
        try:
            handle.write(config)
            handle.flush()
            os.fsync(handle.fileno())
            temporary.replace(WPA_CONF)
        finally:
            temporary.unlink(missing_ok=True)


def run(*args, timeout=5):
    try:
        return subprocess.run(
            args, stdin=subprocess.DEVNULL, capture_output=True,
            text=True, errors="replace", timeout=timeout,
        )
    except (OSError, subprocess.TimeoutExpired):
        return subprocess.CompletedProcess(args, 1, "", "")


def supplicant_running():
    return run(*WPA_CLI, "ping", timeout=1).stdout.strip() == "PONG"


def stop_wifi():
    run("/usr/sbin/dhcpcd", "-4", "-k", "wlan0")
    run(*WPA_CLI, "terminate")
    for _ in range(10):
        if not supplicant_running():
            break
        time.sleep(0.1)
    else:
        raise WifiError("Could not stop the current Wi-Fi connection.")
    run(IP, "addr", "flush", "dev", "wlan0")


def start_wifi(wait):
    run("/usr/sbin/rfkill", "unblock", "wifi")
    if run(IP, "link", "set", "wlan0", "up").returncode:
        raise WifiError("Could not enable wlan0.")
    run("/usr/sbin/iw", "dev", "wlan0", "set", "power_save", "off")
    if run("/usr/sbin/wpa_supplicant", "-B", "-Dnl80211", "-i", "wlan0", "-c", str(WPA_CONF)).returncode:
        raise WifiError("Could not start Wi-Fi authentication.")
    if wait:
        deadline = time.monotonic() + 15
        while time.monotonic() < deadline:
            if "wpa_state=COMPLETED" in run(*WPA_CLI, "status", timeout=1).stdout.splitlines():
                break
            time.sleep(0.5)
        else:
            raise WifiError("Wi-Fi authentication timed out. Check the passphrase and signal.")

    # Ethernet / dhclient uses metric 0. Leave WLAN available as a fallback.
    # dhcpcd's resolv.conf hook is global: a scanning/disconnected wlan0 can
    # otherwise replace DNS supplied by the active Ethernet lease.
    ethernet_default = run(IP, "-4", "route", "show", "default", "dev", "eth0").stdout.strip()
    existing_dns = Path("/etc/resolv.conf")
    try:
        has_dns = any(line.strip().startswith("nameserver ") for line in existing_dns.read_text().splitlines())
    except OSError:
        has_dns = False
    dhcp = ["/usr/sbin/dhcpcd", "-4", "-A", "-m", "3003", "-C", "wpa_supplicant"]
    if ethernet_default or has_dns:
        dhcp.extend(("-C", "resolv.conf"))
    mode = ("-w", "-t", "15") if wait else ("-b",)
    if run(*dhcp, *mode, "wlan0", timeout=18 if wait else 5).returncode:
        raise WifiError("Could not obtain an IPv4 lease on Wi-Fi." if wait else "Could not start Wi-Fi DHCP.")
    if wait:
        addresses = run(IP, "-4", "-o", "addr", "show", "dev", "wlan0", "scope", "global").stdout
        if not addresses.strip():
            raise WifiError("Could not obtain an IPv4 lease on Wi-Fi.")


def main(args):
    if args not in (["connect"], ["reconnect"], ["boot"], ["disconnect"]):
        raise WifiError("Usage: tv-wifi-apply connect < credentials.json | reconnect | disconnect")
    action = args[0]
    with LOCK.open("a") as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            raise WifiError("Wi-Fi is busy. Try again in a moment.") from None

        if action == "disconnect":
            stop_wifi()
            print("Wi-Fi disconnected")
            return
        previous = WPA_CONF.read_bytes() if WPA_CONF.exists() else None
        if action == "connect":
            candidate = build_config(sys.stdin.buffer.read(1025), previous or b"")
            was_running = supplicant_running()
            save_config(candidate)
            try:
                stop_wifi()
                start_wifi(wait=True)
            except WifiError:
                if previous is None:
                    WPA_CONF.unlink(missing_ok=True)
                else:
                    save_config(previous)
                try:
                    stop_wifi()
                    if was_running and previous:
                        start_wifi(wait=False)
                except WifiError:
                    pass
                raise
            print("Connected to Wi-Fi")
        elif previous and re.search(rb"(?m)^[ \t]*network[ \t]*=[ \t]*\{", previous):
            stop_wifi()
            start_wifi(wait=action == "reconnect")
        elif action == "reconnect":
            raise WifiError("No saved Wi-Fi network configured.")


if __name__ == "__main__":
    os.umask(0o077)
    try:
        main(sys.argv[1:])
    except WifiError as error:
        sys.exit(str(error))
    except OSError:
        sys.exit("Could not access the Wi-Fi configuration.")
PYEOF
chmod 755 /usr/local/sbin/tv-wifi-apply

# Auto-connect saved Wi-Fi on boot
cat > /etc/systemd/system/tv-wifi-boot.service << 'EOF'
[Unit]
Description=Connect saved Wi-Fi network for TV client
After=network-pre.target sys-subsystem-net-devices-wlan0.device
BindsTo=sys-subsystem-net-devices-wlan0.device

[Service]
Type=exec
RemainAfterExit=yes
ExecStart=/usr/local/sbin/tv-wifi-apply boot

[Install]
WantedBy=sys-subsystem-net-devices-wlan0.device
EOF
# Migrate the old boot dependency so missing WLAN never delays login.
rm -f /etc/systemd/system/multi-user.target.wants/tv-wifi-boot.service
systemctl daemon-reload
systemctl enable tv-wifi-boot.service

# 9a. System Info 10-Foot Screen (/usr/local/bin/tv-sysinfo)
cat > /usr/local/bin/tv-sysinfo << 'PYEOF'
#!/usr/bin/env python3
import os
import re
import socket
import subprocess
import sys
import tkinter as tk
from pathlib import Path

sys.path.insert(0, "/usr/local/lib")
from tv_surface import Deck


def cmd(args):
    try:
        return subprocess.check_output(
            args, stderr=subprocess.DEVNULL, text=True, errors="replace", timeout=2
        ).strip()
    except (OSError, subprocess.SubprocessError):
        return ""


def get_iface_info(iface):
    interface = Path("/sys/class/net") / iface
    try:
        state = (interface / "operstate").read_text().strip().upper()
        mac = (interface / "address").read_text().strip().upper()
    except OSError:
        return ("Not detected", "—", "—")
    out = cmd(["/usr/sbin/ip", "-4", "-o", "addr", "show", iface])
    m = re.search(r"inet\s+([0-9./]+)", out)
    ip = m.group(1) if m else "No IPv4"
    return (state, ip, mac)


def get_wifi_details():
    link = cmd(["/usr/sbin/iw", "dev", "wlan0", "link"])
    if not link or "Not connected" in link:
        return ("Not connected", "—", None)
    ssid_m = re.search(r"SSID:\s*(.+)", link)
    sig_m = re.search(r"signal:\s*(-?\d+)\s*dBm", link)
    ssid = ssid_m.group(1).strip() if ssid_m else "Connected"
    if sig_m:
        dbm = int(sig_m.group(1))
        pct = max(0, min(100, 2 * (dbm + 100)))
        return (ssid, f"{pct}% ({dbm} dBm)", pct / 100.0)
    return (ssid, "Active", 0.75)


def get_cpu_temp():
    try:
        c = int(Path("/sys/class/thermal/thermal_zone0/temp").read_text()) / 1000
        return f"{c:.1f} °C"
    except (OSError, ValueError):
        return "Unavailable"


def get_mem_info():
    info = {}
    with open("/proc/meminfo") as f:
        for line in f:
            parts = line.split()
            if len(parts) >= 2:
                info[parts[0].rstrip(":")] = int(parts[1])
    total = info.get("MemTotal", 0) / 1024
    avail = info.get("MemAvailable", 0) / 1024
    used = total - avail
    pct = (used / total) if total else 0.0
    return f"{used:.0f} / {total:.0f} MB ({pct*100:.0f}%)", pct


def get_disk_info():
    st = os.statvfs("/")
    total = (st.f_blocks * st.f_frsize) / (1024 ** 3)
    free = (st.f_bavail * st.f_frsize) / (1024 ** 3)
    used = total - free
    pct = (used / total) if total else 0.0
    return f"{used:.1f} / {total:.1f} GB ({free:.1f} GB free)", pct


def get_uptime():
    sec = float(Path("/proc/uptime").read_text().split()[0])
    d = int(sec // 86400)
    h = int((sec % 86400) // 3600)
    m = int((sec % 3600) // 60)
    return f"{d}d {h}h {m}m" if d else f"{h}h {m}m"


def get_display_res():
    out = cmd(["xrandr"])
    m = re.search(r"(\d+x\d+)\s+\d+\.\d+\*", out)
    return m.group(1) if m else "Unavailable"


def get_audio_sink():
    out = cmd(["pactl", "info"])
    m = re.search(r"Default Sink:\s*(.+)", out)
    if not m:
        return "Unavailable"
    sink = m.group(1).strip()
    return "HDMI Audio (vc4)" if "hdmi" in sink.lower() else sink


class SysInfoApp(tk.Tk):
    def __init__(self):
        super().__init__()
        self.title("System & Network Telemetry")
        self.attributes("-fullscreen", True)
        self.bind("<Escape>", lambda e: self.destroy())
        self.bind("<Return>", lambda e: self.destroy())
        self.bind("<KP_Enter>", lambda e: self.destroy())
        self.bind("<Alt-F4>", lambda e: self.destroy())

        self.deck = Deck(self, "System")
        self.page = 0
        self.pages = [
            ("Wireless (wlan0)", self.wifi_rows),
            ("Ethernet (eth0)", self.ethernet_rows),
            ("Compute & storage", self.compute_rows),
            ("Media & output", self.media_rows),
        ]
        self.bind("<Left>", lambda e: self.turn(-1))
        self.bind("<Right>", lambda e: self.turn(1))
        self.bind("<Up>", lambda e: self.turn(-1))
        self.bind("<Down>", lambda e: self.turn(1))
        self.refresh()

    def wifi_rows(self):
        state, address, mac = get_iface_info("wlan0")
        ssid, signal, strength = get_wifi_details()
        return [
            ("Interface state", state), ("Connected SSID", ssid),
            ("IPv4 address", address), ("Signal quality", signal, strength),
            ("Hardware MAC", mac),
        ]

    def ethernet_rows(self):
        state, address, mac = get_iface_info("eth0")
        return [
            ("Interface state", state), ("IPv4 address", address),
            ("Hardware MAC", mac), ("Active gateway", self.gateway),
            ("Device hostname", socket.gethostname()),
        ]

    def compute_rows(self):
        memory, ratio = get_mem_info()
        disk, usage = get_disk_info()
        return [
            ("SoC temperature", get_cpu_temp()), ("Memory used", memory, ratio),
            ("Root storage", disk, usage), ("Uptime", get_uptime()),
        ]

    def media_rows(self):
        usb_ok = bool(cmd(["lsusb", "-d", "37fa:8202"]))
        return [
            ("Linux kernel", os.uname().release), ("Display mode", get_display_res()),
            ("Audio output", get_audio_sink()),
            ("Nanoleaf USB HID", "Connected (37FA:8202)" if usb_ok else "Not Detected"),
        ]

    def turn(self, delta):
        self.page = (self.page + delta) % len(self.pages)
        title, get_rows = self.pages[self.page]
        route = cmd(["/usr/sbin/ip", "-4", "route", "get", "1.1.1.1"])
        interface = re.search(r"\bdev (\S+)", route)
        gateway = re.search(r"\bvia (\S+)", route)
        self.gateway = gateway[1] if gateway else "—"
        active = interface[1] if interface else "Offline"
        rows = []
        full_values = []
        for label, value, *meter in get_rows():
            if len(value) > 27:
                full_values.append(f"{label}: {value}")
                value = value[:26] + "…"
            rows.append((label, value, *meter))
        detail = "\n\n".join([f"{self.page + 1} / {len(self.pages)}\nIPv4 route: {active}", *full_values])
        self.deck.show(rows, -1, title, detail, "← →   Change page      OK or Back   Close")

    def refresh(self):
        self.turn(0)
        self.after(3000, self.refresh)


if __name__ == "__main__":
    SysInfoApp().mainloop()
PYEOF
chmod +x /usr/local/bin/tv-sysinfo

# 9b. Redesigned 10-Foot Wi-Fi Manager with Rounded On-Screen Keyboard (/usr/local/bin/tv-wifi)
cat > /usr/local/bin/tv-wifi << 'PYEOF'
#!/usr/bin/env python3
import json
import queue
import re
import subprocess
import sys
import threading
import tkinter as tk

sys.path.insert(0, "/usr/local/lib")
from tv_surface import ACCENT, DIM, FOCUS, INK, SURFACE, TEXT, Deck
from tv_ui import draw_rounded_rect

LOWER_ROWS = [
    list("1234567890"),
    list("qwertyuiop"),
    list("asdfghjkl-"),
    ["SHIFT"] + list("zxcvbnm") + ["DEL", "CLEAR"],
    list("`=[]\\;',./"),
    ["SPACE", "SHOW/HIDE", "CONNECT", "CANCEL"],
]

UPPER_ROWS = [
    list("!@#$%^&*()"),
    list("QWERTYUIOP"),
    list("ASDFGHJKL_"),
    ["SHIFT"] + list("ZXCVBNM") + ["DEL", "CLEAR"],
    list('~+{}|:"<>?'),
    ["SPACE", "SHOW/HIDE", "CONNECT", "CANCEL"],
]


def run_cmd(args, *, payload=None, timeout=3):
    try:
        result = subprocess.run(
            args, input=payload, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
            text=True, errors="replace", timeout=timeout,
        )
        return result.returncode == 0, result.stdout
    except subprocess.TimeoutExpired:
        return False, "The Wi-Fi operation timed out."
    except OSError:
        return False, "Could not run the Wi-Fi command."


def parse_scan(raw):
    found = {}
    strength = -100
    for line in raw.splitlines():
        if line.startswith("BSS "):
            strength = -100
        signal = re.match(r"\s*signal:\s*(-?\d+)", line)
        if signal:
            strength = int(signal[1])
        network = re.match(r"\s*SSID: (.*)", line)
        if network:
            # iw represents non-printable SSID bytes and literal backslashes as \xNN.
            escaped = network[1].encode("utf-8")
            ssid = re.sub(rb"\\x([0-9a-fA-F]{2})", lambda match: bytes.fromhex(match[1].decode()), escaped)
            if 1 <= len(ssid) <= 32:
                found[ssid] = max(found.get(ssid, strength), strength)
    return sorted(found.items(), key=lambda item: item[1], reverse=True)


def ssid_label(ssid):
    return "".join(char if char.isprintable() or char == " " else "�"
                   for char in ssid.decode("utf-8", "replace"))


class WifiTVApp(tk.Tk):
    def __init__(self):
        super().__init__()
        self.title("Wireless Network Setup")
        self.configure(bg=INK)
        self.attributes("-fullscreen", True)
        self.bind("<Alt-F4>", lambda e: self.destroy())

        self.mode = "scanning"
        self.items = []
        self.list_idx = 0
        self.selected_ssid = b""
        self.password = ""
        self.shift = False
        self.show_pw = False
        self.osk_r = 1
        self.osk_c = 0

        self.deck = Deck(self, "Wi-Fi")
        self.keyboard = tk.Frame(self, bg=INK)
        self.message = ""
        self.status = ""

        self.bind("<Up>", self.on_up)
        self.bind("<Down>", self.on_down)
        self.bind("<Left>", self.on_left)
        self.bind("<Right>", self.on_right)
        self.bind("<Return>", self.on_enter)
        self.bind("<KP_Enter>", self.on_enter)
        self.bind("<Escape>", self.on_back)
        self.bind("<Key>", self.on_raw_key)

        self.scan_networks()

    def update_status(self):
        _, link = run_cmd(["/usr/sbin/iw", "dev", "wlan0", "link"])
        _, ip_out = run_cmd(["/usr/sbin/ip", "-4", "-o", "addr", "show", "wlan0"])
        ip_m = re.search(r"inet\s+([0-9.]+)", ip_out)
        if "Connected to" in link:
            ssid_m = re.search(r"SSID:\s*(.+)", link)
            ssid = ssid_m.group(1).strip() if ssid_m else "Connected"
            ip_txt = ip_m.group(1) if ip_m else "Waiting for IPv4"
            self.status = f"Connected to {ssid}\n{ip_txt}"
        else:
            self.status = "Wi-Fi disconnected"

    def run_task(self, work, finished):
        result = queue.SimpleQueue()

        def poll():
            try:
                value = result.get_nowait()
            except queue.Empty:
                self.after(80, poll)
            else:
                finished(*value)

        threading.Thread(target=lambda: result.put(work()), daemon=True).start()
        self.after(80, poll)

    def scan_networks(self):
        self.mode = "scanning"
        self.show_message("Scanning for networks…", "Back   Close")

        def worker():
            run_cmd(["sudo", "-n", "/usr/sbin/rfkill", "unblock", "wifi"])
            run_cmd(["sudo", "-n", "/usr/sbin/ip", "link", "set", "wlan0", "up"])
            return run_cmd(["sudo", "-n", "/usr/sbin/iw", "dev", "wlan0", "scan"], timeout=20)

        self.run_task(worker, self.render_network_list)

    def hide_keyboard(self):
        self.keyboard.pack_forget()
        for child in self.keyboard.winfo_children():
            child.destroy()
        self.deck.pack(fill="both", expand=True)
        self.password = ""

    def show_message(self, heading, hint, detail=""):
        self.hide_keyboard()
        self.deck.show([("Wireless setup", "")], -1, heading, detail, hint)

    def render_network_list(self, ok, raw):
        self.mode = "list"
        self.update_status()
        networks = parse_scan(raw) if ok else []
        self.message = "" if networks else ("No networks found." if ok else "Scan failed. Try scanning again.")
        self.items = [("rescan", "Rescan networks", None)]
        for ssid, dbm in networks:
            pct = max(0, min(100, 2 * (dbm + 100)))
            self.items.append((ssid, ssid_label(ssid), pct))
        self.items.append(("disconnect", "Disconnect Wi-Fi", None))
        self.items.append(("close", "Done", None))
        self.list_idx = 0
        self.redraw_list()

    def redraw_list(self):
        _, selected, signal = self.items[self.list_idx]
        rows = [(name if len(name) <= 24 else name[:23] + "…",
                 "" if pct is None else f"{pct}%", None if pct is None else pct / 100)
                for _, name, pct in self.items]
        detail = "\n\n".join(filter(None, (self.status, self.message,
                           "OK opens the password keyboard." if signal is not None else "")))
        self.deck.show(rows, self.list_idx, selected, detail,
                       "↑ ↓   Browse networks      OK   Connect / Select      Back   Close")

    def open_osk(self, ssid):
        self.mode = "osk"
        self.selected_ssid = ssid
        self.password = ""
        self.shift = False
        self.show_pw = False
        self.osk_r = 1
        self.osk_c = 0
        self.deck.pack_forget()
        self.keyboard.pack(fill="both", expand=True, padx=44, pady=25)
        tk.Label(self.keyboard, text=f"Wi-Fi  /  {ssid_label(ssid)}",
                 font=("DejaVu Sans", -28, "bold"), fg=FOCUS, bg=INK).pack(anchor="w")
        self.password_label = tk.Label(self.keyboard, bg=INK, fg=TEXT,
                                       font=("DejaVu Sans", -23), anchor="w")
        self.password_label.pack(fill="x", pady=(8, 10))
        self.keys = tk.Canvas(self.keyboard, bg=INK, highlightthickness=0, bd=0)
        self.keys.pack(fill="both", expand=True)
        self.keys.bind("<Configure>", self.redraw_osk)
        tk.Label(self.keyboard, text="↑ ↓ ← →   Move     OK   Press key     Back   Cancel to networks     USB keyboard supported",
                 font=("DejaVu Sans", -19), fg=DIM, bg=INK).pack(anchor="w", pady=(12, 0))
        self.redraw_osk()

    def redraw_osk(self, _event=None):
        display = self.password if self.show_pw else "•" * len(self.password)
        if len(display) > 40:
            display = "…" + display[-40:]
        self.password_label.config(text=display or "Passphrase  ·  Leave blank for an open network")
        rows = UPPER_ROWS if self.shift else LOWER_ROWS
        width, height = self.keys.winfo_width(), self.keys.winfo_height()
        if width < 100 or height < 100:
            return
        self.keys.delete("all")
        gap = 8
        row_height = (height - gap * (len(rows) - 1)) / len(rows)
        font_size = max(15, round(height / 30))
        for r_idx, row in enumerate(rows):
            top = r_idx * (row_height + gap)
            key_width = (width - gap * (len(row) - 1)) / len(row)
            for c_idx, key in enumerate(row):
                left = c_idx * (key_width + gap)
                active = (r_idx, c_idx) == (self.osk_r, self.osk_c)
                fill, foreground = (FOCUS, INK) if active else (SURFACE, ACCENT if key == "CONNECT" else TEXT)
                draw_rounded_rect(self.keys, left, top, left + key_width, top + row_height,
                                  r=12, fill=fill)
                self.keys.create_text(left + key_width / 2, top + row_height / 2,
                                      text=key, fill=foreground, font=("DejaVu Sans", -font_size, "bold"))

    def trigger_osk_key(self, key):
        if key == "SHIFT":
            self.shift = not self.shift
        elif key == "DEL":
            self.password = self.password[:-1]
        elif key == "CLEAR":
            self.password = ""
        elif key == "SPACE":
            self.password = (self.password + " ")[:64]
        elif key == "SHOW/HIDE":
            self.show_pw = not self.show_pw
        elif key == "CANCEL":
            self.return_to_list()
            return
        elif key == "CONNECT":
            self.connect_wifi(self.selected_ssid, self.password)
            return
        else:
            self.password = (self.password + key)[:64]
        self.redraw_osk()

    def connect_wifi(self, ssid, psk):
        self.mode = "busy"
        self.show_message("Connecting…", "", ssid_label(ssid))
        self.run_task(
            lambda: run_cmd(
                ["sudo", "-n", "/usr/local/sbin/tv-wifi-apply", "connect"],
                payload=json.dumps([ssid.hex(), psk]), timeout=90,
            ),
            self.finish_operation,
        )

    def finish_operation(self, ok, output):
        self.update_status()
        if ok:
            self.message = ""
            self.list_idx = len(self.items) - 1
            self.return_to_list()
        else:
            self.mode = "error"
            message = output.strip().splitlines()[-1] if output.strip() else "Please try again."
            self.show_message("Wi-Fi operation failed", "OK or Back   Return to networks", message)

    def return_to_list(self):
        self.hide_keyboard()
        self.mode = "list"
        self.redraw_list()

    def move(self, delta):
        if self.mode == "list":
            self.list_idx = (self.list_idx + delta) % len(self.items)
            self.redraw_list()
        elif self.mode == "osk":
            rows = UPPER_ROWS if self.shift else LOWER_ROWS
            current_width = len(rows[self.osk_r])
            self.osk_r = (self.osk_r + delta) % len(rows)
            self.osk_c = int((self.osk_c + 0.5) * len(rows[self.osk_r]) / current_width)
            self.redraw_osk()

    def on_up(self, _):
        self.move(-1)

    def on_down(self, _):
        self.move(1)

    def on_left(self, _):
        if self.mode == "osk":
            rows = UPPER_ROWS if self.shift else LOWER_ROWS
            self.osk_c = (self.osk_c - 1) % len(rows[self.osk_r])
            self.redraw_osk()

    def on_right(self, _):
        if self.mode == "osk":
            rows = UPPER_ROWS if self.shift else LOWER_ROWS
            self.osk_c = (self.osk_c + 1) % len(rows[self.osk_r])
            self.redraw_osk()

    def on_enter(self, _):
        if self.mode == "list":
            code, _, _ = self.items[self.list_idx]
            if code == "rescan":
                self.scan_networks()
            elif code == "disconnect":
                self.mode = "busy"
                self.show_message("Disconnecting Wi-Fi…", "")
                self.run_task(lambda: run_cmd(
                    ["sudo", "-n", "/usr/local/sbin/tv-wifi-apply", "disconnect"], timeout=25
                ), self.finish_operation)
            elif code == "close":
                self.destroy()
            else:
                self.open_osk(code)
        elif self.mode == "osk":
            rows = UPPER_ROWS if self.shift else LOWER_ROWS
            self.trigger_osk_key(rows[self.osk_r][self.osk_c])
        elif self.mode == "error":
            self.return_to_list()

    def on_back(self, _):
        if self.mode in ("osk", "error"):
            self.return_to_list()
        elif self.mode in ("list", "scanning"):
            self.destroy()

    def on_raw_key(self, event):
        if self.mode != "osk":
            return
        if event.keysym == "BackSpace":
            self.password = self.password[:-1]
            self.redraw_osk()
        elif event.char and len(event.char) == 1 and 32 <= ord(event.char) <= 126:
            self.password = (self.password + event.char)[:64]
            self.redraw_osk()


if __name__ == "__main__":
    WifiTVApp().mainloop()
PYEOF
chmod +x /usr/local/bin/tv-wifi

# 9c. Redesigned 10-Foot Audio & Display Controls (/usr/local/bin/tv-av-settings)
cat > /usr/local/bin/tv-av-settings << 'PYEOF'
#!/usr/bin/env python3
import json
import os
from pathlib import Path
import re
import signal
import subprocess
import sys
import threading
import tkinter as tk

sys.path.insert(0, "/usr/local/lib")
import tv_audio
from tv_surface import Deck


def reload_flex_launcher():
    # Match the app store's restart behavior: the TV session relaunches Flex
    # when the launcher owning this screen exits.
    pid = os.getppid()
    while pid > 1:
        try:
            process = Path(f"/proc/{pid}")
            name = (process / "comm").read_text().strip()
            status = (process / "stat").read_text().rpartition(") ")[2].split()
            if name == "flex-launcher":
                os.kill(pid, signal.SIGTERM)
                return True
            pid = int(status[1])
        except (OSError, ValueError, IndexError):
            return False
    return False


class AVSettingsApp(tk.Tk):
    def __init__(self):
        super().__init__()
        self.title("Audio & UI")
        self.attributes("-fullscreen", True)
        self.bind("<Escape>", self.on_back)
        self.bind("<Alt-F4>", self.on_back)
        self.bind("<Up>", self.on_up)
        self.bind("<Down>", self.on_down)
        self.bind("<Left>", self.on_left)
        self.bind("<Right>", self.on_right)
        self.bind("<Return>", self.on_enter)
        self.bind("<KP_Enter>", self.on_enter)

        self.idx = 0
        self.options = [
            ("vol", "Master volume", "Overall output level"),
            ("balance", "Stereo balance", "Left ↔ right channel level"),
            ("bass", "Bass", "Low shelf at 105 Hz · −18 to +12 dB"),
            ("treble", "Treble", "High shelf at 5.5 kHz"),
            ("mute", "Mute output", "Toggle sound on or off"),
            ("output", "Output device", "Choose Automatic or a preferred audio device"),
            ("test_audio", "Stereo channel test", "Play a left / right speaker test"),
            ("receiver", "Phone audio", "Receive Bluetooth or AirPlay audio"),
            ("wallpaper", "Wallpaper color", "Choose a palette for the aurora wallpaper"),
            ("restart_ui", "Restart TV session", "Reload launcher and Nanoleaf session"),
            ("close", "Done", "Return to the launcher"),
        ]
        self.balance = 0
        self.audio = tv_audio
        self.deck = Deck(self, "Audio & UI")
        self.deck.bind("<Configure>", self.paint_wallpaper_preview, add="+")
        self.message = ""
        self.test_running = False
        self.output_names = {}
        self.wallpaper = None
        self.wallpaper_page = ""
        self.wallpaper_dirty = False
        self.refresh_audio()
        self.render()

    @staticmethod
    def _run(args, timeout=3):
        try:
            return subprocess.run(args, check=False, capture_output=True, text=True, timeout=timeout)
        except (OSError, subprocess.SubprocessError):
            return None

    @classmethod
    def _output(cls, args):
        result = cls._run(args)
        return result.stdout.strip() if result and result.returncode == 0 else ""

    def refresh_output_names(self):
        names = self._output(["pactl", "--format=json", "list", "sinks"])
        if names:
            try:
                self.output_names = {sink["name"]: sink["description"] for sink in json.loads(names)}
            except (TypeError, KeyError, ValueError):
                self.output_names = {}

    def refresh_volume(self):
        self.sink = self.audio.volume_sink()
        volume = self._output(["pactl", "get-sink-volume", self.sink])
        levels = [int(value) for value in re.findall(r"(\d+)%", volume)]
        self.channel_count = len(levels)
        self.left_pct = levels[0] if levels else 0
        self.right_pct = levels[1] if len(levels) > 1 else self.left_pct
        self.vol_pct = max(levels, default=0)
        if self.channel_count == 2 and self.vol_pct:
            self.balance = round(100 * (self.right_pct - self.left_pct) / self.vol_pct)
        mute = self._output(["pactl", "get-sink-mute", self.sink])
        self.muted = "yes" in mute.lower()

    def refresh_audio(self):
        self.refresh_output_names()
        self.refresh_volume()
        self.tone_values = self.audio.settings()
        self.sinks = self.audio.outputs()

    def set_audio(self, *args):
        result = self._run(["pactl", *args])
        self.message = "" if result and result.returncode == 0 else "Could not change the sound setting."

    def _set_channels(self):
        master = max(0, min(100, self.vol_pct))
        if self.channel_count != 2:
            self.set_audio("set-sink-volume", self.sink, f"{master}%")
            return
        if self.balance < 0:
            left, right = master, round(master * (100 + self.balance) / 100)
        else:
            left, right = round(master * (100 - self.balance) / 100), master
        self.set_audio("set-sink-volume", self.sink, f"{left}%", f"{right}%")

    def selected_output(self):
        configured = self.tone_values["output"]
        return configured if configured else "auto"

    def render(self):
        if self.wallpaper_page:
            self.render_wallpaper()
            return
        out = self.selected_output()
        output = ("Automatic" if out == "auto" else
                  self.output_names.get(out) or f"{out} (unavailable)")
        active = self.sink
        if active == "@DEFAULT_SINK@":
            active = self._output(["pactl", "get-default-sink"])
        active_label = (self.output_names.get(active) or active) if active in self.sinks else "Unavailable"
        short_output = output if len(output) <= 23 else output[:22] + "…"
        stereo = self.channel_count == 2
        balance = "Centre" if not self.balance else f"{abs(self.balance)}% {'R' if self.balance > 0 else 'L'}"
        values = {
            "vol": f"{self.vol_pct}%" if self.channel_count else "Unavailable",
            "balance": balance if stereo else "Unavailable",
            "bass": f"{self.tone_values['bass']:+d} dB",
            "treble": f"{self.tone_values['treble']:+d} dB",
            "mute": ("On" if self.muted else "Off") if self.channel_count else "Unavailable",
            "output": short_output,
            "receiver": "›",
            "wallpaper": self.wallpaper_current if self.wallpaper else "›",
        }
        meters = {
            "vol": self.vol_pct / 100 if self.channel_count else None,
            "balance": (100 + self.balance) / 200 if stereo else None,
            "bass": self.audio.tone_fraction("bass", self.tone_values["bass"]),
            "treble": self.audio.tone_fraction("treble", self.tone_values["treble"]),
        }
        rows = [(label, values.get(code, ""), meters.get(code)) for code, label, _ in self.options]
        channels = f"Left {self.left_pct}%   ·   Right {self.right_pct}%" if stereo else ""
        detail = "\n\n".join(filter(None, (self.message, f"Preference: {output}",
                                             f"Active: {active_label}", channels)))
        self.deck.show(rows, self.idx, self.options[self.idx][2],
                       detail,
                       "↑ ↓   Browse      ← →   Adjust      OK   Select      Back   Close")

    def on_up(self, _event):
        if self.wallpaper_page:
            return self.move_wallpaper(-1)
        self.idx = (self.idx - 1) % len(self.options)
        self.render()
        return "break"

    def on_down(self, _event):
        if self.wallpaper_page:
            return self.move_wallpaper(1)
        self.idx = (self.idx + 1) % len(self.options)
        self.render()
        return "break"

    def on_left(self, _event):
        if self.wallpaper_page:
            return self.move_wallpaper(-1)
        self.adjust(-1)
        return "break"

    def on_right(self, _event):
        if self.wallpaper_page:
            return self.move_wallpaper(1)
        self.adjust(1)
        return "break"

    def adjust(self, direction):
        code = self.options[self.idx][0]
        if code in ("vol", "balance"):
            self.refresh_volume()
        if code == "vol" and self.channel_count:
            self.vol_pct = max(0, min(100, self.vol_pct + direction * 5))
            self._set_channels()
        elif code == "balance" and self.channel_count == 2:
            self.balance = max(-100, min(100, self.balance + direction * 5))
            self._set_channels()
        elif code in ("bass", "treble"):
            ok = self.audio.adjust(code, direction)
            self.message = "" if ok else "Sound filter unavailable. Try restarting the TV session."
        elif code == "output":
            self.cycle_output(direction)
            return
        else:
            return
        self.refresh_audio()
        self.render()

    def cycle_output(self, direction):
        self.refresh_audio()
        choices = ["auto", *self.sinks]
        selected = self.selected_output()
        if len(choices) == 1 and selected == "auto":
            self.message = "No audio outputs found."
            self.render()
            return
        data = self.tone_values.copy()
        current = choices.index(selected) if selected in choices else (-1 if direction > 0 else 0)
        data["output"] = choices[(current + direction) % len(choices)]
        try:
            self.audio.save(data)
            self.message = "Switching output…"
            self.after(1500, self.output_changed)
        except OSError:
            self.message = "Could not save the selected output."
        self.refresh_audio()
        self.render()

    def output_changed(self):
        if self.message == "Switching output…":
            self.message = ""
        self.refresh_audio()
        self.render()

    def play_test(self):
        if self.test_running:
            return
        self.test_running = True
        self.message = "Playing left and right channel test…"

        def play():
            return self._run(["speaker-test", "-c", "2", "-t", "wav", "-l", "1"], timeout=12)

        results = []
        worker = threading.Thread(target=lambda: results.append(play()), daemon=True)

        def finish():
            if worker.is_alive():
                self.after(100, finish)
                return
            result = results[0] if results else None
            self.test_running = False
            self.message = "Stereo test finished." if result and result.returncode == 0 else "Could not play the stereo test."
            self.render()

        worker.start()
        self.after(100, finish)

    def open_wallpaper(self):
        if self.wallpaper is None:
            try:
                import tv_wallpaper
                self.wallpaper_current = tv_wallpaper.current()
            except (ImportError, OSError, ValueError):
                self.message = "Wallpaper colors are unavailable."
                self.render()
                return
            self.wallpaper = tv_wallpaper
            self.wallpaper_names = tuple(tv_wallpaper.COLORS)
        self.wallpaper_idx = (
            self.wallpaper_names.index(self.wallpaper_current)
            if self.wallpaper_current in self.wallpaper_names else 0
        )
        self.wallpaper_page = "colors"
        self.wallpaper_status = ""
        self.render()

    def move_wallpaper(self, direction):
        if self.wallpaper_page == "confirm":
            self.wallpaper_confirm = (self.wallpaper_confirm + direction) % 2
        else:
            self.wallpaper_idx = (self.wallpaper_idx + direction) % len(self.wallpaper_names)
            self.wallpaper_status = ""
        self.render()
        return "break"

    def render_wallpaper(self):
        name = self.wallpaper_names[self.wallpaper_idx]
        if self.wallpaper_page == "confirm":
            rows = [("Apply palette", name), ("Keep browsing", "")]
            detail = self.wallpaper_status or "The launcher reloads when you leave settings."
            self.deck.show(rows, self.wallpaper_confirm, "Apply this wallpaper?", detail,
                           "↑ ↓   Choose      OK   Confirm      Back   Colors")
        else:
            rows = [(color, "Current" if color == self.wallpaper_current else "")
                    for color in self.wallpaper_names]
            detail = self.wallpaper_status or "Preview of the selected palette"
            self.deck.show(rows, self.wallpaper_idx, name, detail,
                           "↑ ↓   Browse colors      OK   Select      Back   Audio & UI")
        self.paint_wallpaper_preview()

    def paint_wallpaper_preview(self, _event=None):
        if not self.wallpaper_page:
            return
        canvas = self.deck
        width, height = canvas.winfo_width(), canvas.winfo_height()
        if min(width, height) < 100:
            return
        name = self.wallpaper_names[self.wallpaper_idx]
        scale = min(width / 1920, height / 1080)
        left, top = round(104 * scale), round(height * .64)
        preview_width = round(510 * scale)
        bottom = top + round(preview_width * 9 / 16)
        canvas.delete("wallpaper-preview")
        background_path = getattr(self.wallpaper, "background_path", None)
        accent_fn = getattr(self.wallpaper, "accent", None)
        try:
            accent = accent_fn(name) if callable(accent_fn) else self.wallpaper.COLORS[name]
        except (OSError, TypeError, ValueError):
            accent = self.wallpaper.COLORS[name]
        canvas.create_rectangle(left, top, left + preview_width, bottom,
                                fill=self.wallpaper.COLORS[name], outline=accent,
                                width=max(1, round(3 * scale)), tags="wallpaper-preview")
        if callable(background_path):
            try:
                from PIL import Image, ImageTk
                try:
                    image_path = background_path(name)
                except TypeError:
                    image_path = background_path()
                image = Image.open(image_path).convert("RGB")
                image.thumbnail((max(1, preview_width), max(1, bottom - top)))
                self._wallpaper_photo = ImageTk.PhotoImage(image, master=canvas)
                canvas.create_image(left, top, image=self._wallpaper_photo, anchor="nw",
                                    tags="wallpaper-preview")
                canvas.create_rectangle(left, top, left + preview_width, bottom,
                                        outline=accent, width=max(1, round(3 * scale)),
                                        tags="wallpaper-preview")
            except (OSError, ValueError):
                pass

    def select_wallpaper(self):
        name = self.wallpaper_names[self.wallpaper_idx]
        if self.wallpaper_page == "colors":
            self.wallpaper_page = "confirm"
            self.wallpaper_confirm = 0
            self.wallpaper_status = ""
        elif self.wallpaper_confirm == 1:
            self.wallpaper_page = "colors"
            self.wallpaper_status = ""
        else:
            try:
                self.wallpaper.apply(name)
            except (OSError, RuntimeError, ValueError):
                self.wallpaper_status = "Could not save this color. Try again."
            else:
                self.wallpaper_current = name
                self.wallpaper_dirty = True
                self.wallpaper_page = "colors"
                self.wallpaper_status = "Saved. The launcher reloads when you leave."
        self.render()

    def restart_session(self):
        try:
            subprocess.Popen(["sudo", "-n", "/usr/bin/systemctl", "restart", "getty@tty1"])
        except OSError:
            self.message = "Could not restart the TV session."
            self.render()
        else:
            self.destroy()

    def close_settings(self):
        if self.wallpaper_dirty and not reload_flex_launcher():
            self.restart_session()
        else:
            self.destroy()

    def on_back(self, _event):
        if self.wallpaper_page == "confirm":
            self.wallpaper_page = "colors"
            self.wallpaper_status = ""
            self.render()
        elif self.wallpaper_page:
            self.wallpaper_page = ""
            self.message = "Wallpaper saved. Reloads when you leave settings." if self.wallpaper_dirty else ""
            self.render()
        else:
            self.close_settings()
        return "break"

    def on_enter(self, _event):
        if self.wallpaper_page:
            self.select_wallpaper()
            return "break"
        code = self.options[self.idx][0]
        if code == "mute":
            self.set_audio("set-sink-mute", self.audio.volume_sink(), "toggle")
        elif code == "output":
            self.cycle_output(1)
            return "break"
        elif code == "test_audio":
            self.play_test()
        elif code == "receiver":
            try:
                subprocess.Popen(["/usr/local/bin/launch-bluetooth-audio"])
            except OSError:
                self.message = "Could not open Phone audio."
                self.render()
            return "break"
        elif code == "wallpaper":
            self.open_wallpaper()
            return "break"
        elif code == "restart_ui":
            self.restart_session()
            return "break"
        elif code == "close":
            self.close_settings()
            return "break"
        else:
            self.adjust(1)
            return "break"
        self.refresh_audio()
        self.render()
        return "break"


if __name__ == "__main__":
    AVSettingsApp().mainloop()
PYEOF
chmod +x /usr/local/bin/tv-av-settings
