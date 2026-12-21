# --- 9. Configure Native Wi-Fi Helper & Redesigned 10-Foot Options Screens ---
log "Installing Wi-Fi manager, System Info, and Audio/UI screens..."

# Remove any legacy competing ifupdown wlan0 block if present
if [[ -f /etc/network/interfaces ]]; then
    sed -i '/# Wi-Fi (managed via TV Options/,+3d' /etc/network/interfaces
fi

if [[ ! -f /etc/wpa_supplicant/wpa_supplicant.conf ]]; then
    mkdir -p /etc/wpa_supplicant
    cat > /etc/wpa_supplicant/wpa_supplicant.conf << 'EOF'
ctrl_interface=DIR=/var/run/wpa_supplicant GROUP=netdev
update_config=1
country=AT
EOF
    chmod 600 /etc/wpa_supplicant/wpa_supplicant.conf
fi

cat > /usr/local/sbin/tv-wifi-apply << 'EOF'
#!/usr/bin/env bash
set -uo pipefail

ACTION="${1:-}"
SSID="${2:-}"
PSK="${3:-}"
WPA_CONF="/etc/wpa_supplicant/wpa_supplicant.conf"

start_wifi() {
    if [[ ! -f "$WPA_CONF" ]] || ! grep -q "network={" "$WPA_CONF"; then
        echo "No saved Wi-Fi network configured." >&2
        return 1
    fi

    /usr/sbin/rfkill unblock wifi 2>/dev/null || true
    dhcpcd -k wlan0 >/dev/null 2>&1 || true
    pkill -f "dhcpcd.*wlan0" 2>/dev/null || true
    pkill -f "wpa_supplicant.*wlan0" 2>/dev/null || true
    sleep 0.5
    rm -f /var/run/wpa_supplicant/wlan0

    /usr/sbin/ip addr flush dev wlan0 2>/dev/null || true
    /usr/sbin/ip link set wlan0 up
    /usr/sbin/iw dev wlan0 set power_save off 2>/dev/null || true

    if ! WPA_OUT=$(wpa_supplicant -B -Dnl80211 -i wlan0 -c "$WPA_CONF" 2>&1); then
        echo "wpa_supplicant error: ${WPA_OUT##*$'\n'}" >&2
        return 1
    fi

    local state="UNKNOWN"
    local connected=false
    for _ in $(seq 1 30); do
        state=$(wpa_cli -i wlan0 status 2>/dev/null | awk -F= '/^wpa_state=/{print $2}')
        if [[ "$state" == "COMPLETED" ]]; then
            connected=true
            break
        fi
        sleep 0.5
    done

    if [[ "$connected" != "true" ]]; then
        echo "Wi-Fi handshake failed (state: ${state:-UNKNOWN}) - check password." >&2
        return 1
    fi

    if ! DHCP_OUT=$(dhcpcd -4 -A -w -t 15 wlan0 2>&1); then
        echo "DHCP error: ${DHCP_OUT##*$'\n'}" >&2
        return 1
    fi

    local ip_addr
    ip_addr=$(/usr/sbin/ip -4 -o addr show wlan0 | awk '{print $4}' | head -n 1)
    if [[ -n "$ip_addr" ]]; then
        echo "Connected to Wi-Fi ($ip_addr)"
        return 0
    fi

    echo "Connected to Wi-Fi, but DHCP did not assign an IPv4 address." >&2
    return 1
}

case "$ACTION" in
    disconnect)
        dhcpcd -k wlan0 >/dev/null 2>&1 || true
        pkill -f "dhcpcd.*wlan0" 2>/dev/null || true
        pkill -f "wpa_supplicant.*wlan0" 2>/dev/null || true
        rm -f /var/run/wpa_supplicant/wlan0
        /usr/sbin/ip addr flush dev wlan0 2>/dev/null || true
        echo "Wi-Fi disconnected"
        ;;
    reconnect)
        start_wifi
        ;;
    connect)
        if [[ -z "$SSID" ]]; then
            echo "Usage: tv-wifi-apply connect <SSID> [PSK]" >&2
            exit 1
        fi
        mkdir -p /etc/wpa_supplicant
        cat > "$WPA_CONF" << 'CONF'
ctrl_interface=DIR=/var/run/wpa_supplicant GROUP=netdev
update_config=1
country=AT
CONF
        if [[ -z "$PSK" ]]; then
            cat >> "$WPA_CONF" << OPENNET

network={
    ssid="${SSID}"
    scan_ssid=1
    key_mgmt=NONE
}
OPENNET
        else
            wpa_passphrase "$SSID" "$PSK" | grep -v '^[[:space:]]*#psk=' >> "$WPA_CONF"
        fi
        chmod 600 "$WPA_CONF"
        start_wifi
        ;;
    *)
        echo "Usage: tv-wifi-apply connect <SSID> [PSK] | reconnect | disconnect" >&2
        exit 1
        ;;
esac
EOF
chmod 755 /usr/local/sbin/tv-wifi-apply

# Auto-connect saved Wi-Fi on boot
cat > /etc/systemd/system/tv-wifi-boot.service << 'EOF'
[Unit]
Description=Connect saved Wi-Fi network for TV client
After=network-pre.target systemd-udevd.service
Wants=network-online.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=-/usr/local/sbin/tv-wifi-apply reconnect

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable tv-wifi-boot.service 2>/dev/null || true

# 9a. System Info 10-Foot Screen (/usr/local/bin/tv-sysinfo)
cat > /usr/local/bin/tv-sysinfo << 'PYEOF'
#!/usr/bin/env python3
import os
import re
import socket
import subprocess
import sys
import tkinter as tk

sys.path.insert(0, "/usr/local/lib")
from tv_ui import (
    AMBER,
    BG_CANVAS,
    BG_CARD,
    BG_ELEVATED,
    CORAL,
    IVORY,
    MINT,
    PillBadge,
    RoundedCard,
    RoundedMeter,
    STONE,
)


def cmd(args):
    try:
        return subprocess.check_output(args, stderr=subprocess.DEVNULL, text=True).strip()
    except Exception:
        return ""


def get_iface_info(iface):
    state_path = f"/sys/class/net/{iface}/operstate"
    if not os.path.exists(state_path):
        return ("NOT DETECTED", "â€”", "â€”")
    state = open(state_path).read().strip().upper()
    mac = open(f"/sys/class/net/{iface}/address").read().strip().upper()
    out = cmd(["/usr/sbin/ip", "-4", "-o", "addr", "show", iface])
    m = re.search(r"inet\s+([0-9./]+)", out)
    ip = m.group(1) if m else "No IPv4"
    return (state, ip, mac)


def get_wifi_details():
    link = cmd(["/usr/sbin/iw", "dev", "wlan0", "link"])
    if not link or "Not connected" in link:
        return ("Not Connected", "â€”", 0.0)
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
        c = int(open("/sys/class/thermal/thermal_zone0/temp").read().strip()) / 1000.0
        return f"{c:.1f} Â°C", min(1.0, max(0.0, (c - 30.0) / 55.0))
    except Exception:
        return "N/A", 0.0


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
    sec = float(open("/proc/uptime").read().split()[0])
    d = int(sec // 86400)
    h = int((sec % 86400) // 3600)
    m = int((sec % 3600) // 60)
    return f"{d}d {h}h {m}m" if d else f"{h}h {m}m"


def get_display_res():
    out = cmd(["xrandr"])
    m = re.search(r"(\d+x\d+)\s+\d+\.\d+\*", out)
    return m.group(1) if m else "1920x1080"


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
        self.configure(bg=BG_CANVAS)
        self.attributes("-fullscreen", True)
        self.bind("<Escape>", lambda e: self.destroy())
        self.bind("<Return>", lambda e: self.destroy())
        self.bind("<Alt-F4>", lambda e: self.destroy())

        header = tk.Frame(self, bg=BG_CANVAS)
        header.pack(fill="x", padx=56, pady=(36, 16))

        left_h = tk.Frame(header, bg=BG_CANVAS)
        left_h.pack(side="left")
        tk.Label(left_h, text="HARDWARE & NETWORK TELEMETRY", font=("DejaVu Sans", 13, "bold"), fg=AMBER, bg=BG_CANVAS).pack(anchor="w")
        tk.Label(left_h, text="System Overview", font=("DejaVu Sans", 30, "bold"), fg=IVORY, bg=BG_CANVAS).pack(anchor="w")

        self.close_badge = PillBadge(header, text="OK / Back: Return", fg=BG_CANVAS, bg=AMBER, border=AMBER)
        self.close_badge.pack(side="right")

        grid = tk.Frame(self, bg=BG_CANVAS)
        grid.pack(fill="both", expand=True, padx=56, pady=(4, 36))
        grid.columnconfigure(0, weight=1, uniform="col")
        grid.columnconfigure(1, weight=1, uniform="col")
        grid.rowconfigure(0, weight=1)
        grid.rowconfigure(1, weight=1)

        self.fields = {}
        self.meters = {}

        self.build_card(grid, 0, 0, "01  WIRELESS (WLAN0)", [
            ("wifi_state", "Interface State"),
            ("wifi_ssid", "Connected SSID"),
            ("wifi_ip", "IPv4 Address"),
            ("wifi_sig", "Signal Quality"),
            ("wifi_mac", "Hardware MAC"),
        ], meter_key="wifi_meter")

        self.build_card(grid, 0, 1, "02  ETHERNET (ETH0) & ROUTING", [
            ("eth_state", "Interface State"),
            ("eth_ip", "IPv4 Address"),
            ("eth_mac", "Hardware MAC"),
            ("gw", "Default Gateway"),
            ("host", "Device Hostname"),
        ])

        self.build_card(grid, 1, 0, "03  COMPUTE & THERMALS", [
            ("temp", "SoC Temperature"),
            ("mem", "Memory Allocation"),
            ("disk", "NVMe / Root Storage"),
            ("uptime", "Continuous Uptime"),
        ], meter_key="mem_meter")

        self.build_card(grid, 1, 1, "04  MEDIA & OUTPUT PIPELINE", [
            ("kernel", "Linux Kernel"),
            ("res", "Active Display Mode"),
            ("audio", "PipeWire Output Sink"),
            ("nanoleaf", "Nanoleaf USB HID"),
        ])

        self.refresh()

    def build_card(self, parent, row, col, title, rows, meter_key=None):
        card = RoundedCard(parent, radius=24, bg_color=BG_CARD, pad_x=26, pad_y=20)
        card.grid(row=row, column=col, sticky="nsew", padx=12, pady=12)
        tk.Label(card.inner, text=title, font=("DejaVu Sans", 14, "bold"), fg=AMBER, bg=BG_CARD).pack(anchor="w", pady=(0, 12))

        for key, label in rows:
            line = tk.Frame(card.inner, bg=BG_CARD)
            line.pack(fill="x", pady=5)
            tk.Label(line, text=label, font=("DejaVu Sans", 15), fg=STONE, bg=BG_CARD).pack(side="left")
            val = tk.Label(line, text="...", font=("DejaVu Sans", 15, "bold"), fg=IVORY, bg=BG_CARD)
            val.pack(side="right")
            self.fields[key] = val

        if meter_key:
            m = RoundedMeter(card.inner, value=0.0, fill_color=AMBER, track_color=BG_ELEVATED, parent_bg=BG_CARD, height=12)
            m.pack(fill="x", pady=(14, 0))
            self.meters[meter_key] = m

    def refresh(self):
        eth_state, eth_ip, eth_mac = get_iface_info("eth0")
        wifi_state, wifi_ip, wifi_mac = get_iface_info("wlan0")
        ssid, sig, sig_ratio = get_wifi_details()
        gw_out = cmd(["/usr/sbin/ip", "route", "show", "default"])
        gw_m = re.search(r"default via ([0-9.]+)", gw_out)
        temp_txt, _ = get_cpu_temp()
        mem_txt, mem_ratio = get_mem_info()
        disk_txt, _ = get_disk_info()
        usb_ok = bool(cmd(["lsusb", "-d", "37fa:8202"]))

        self.fields["eth_state"].config(text=eth_state, fg=MINT if eth_state == "UP" else STONE)
        self.fields["eth_ip"].config(text=eth_ip)
        self.fields["eth_mac"].config(text=eth_mac)
        self.fields["gw"].config(text=gw_m.group(1) if gw_m else "None")
        self.fields["host"].config(text=socket.gethostname())

        self.fields["wifi_state"].config(text=wifi_state, fg=MINT if wifi_state == "UP" else CORAL)
        self.fields["wifi_ssid"].config(text=ssid)
        self.fields["wifi_ip"].config(text=wifi_ip)
        self.fields["wifi_sig"].config(text=sig)
        self.fields["wifi_mac"].config(text=wifi_mac)
        self.meters["wifi_meter"].set_value(sig_ratio, fill_color=MINT if sig_ratio > 0.3 else AMBER)

        self.fields["temp"].config(text=temp_txt)
        self.fields["mem"].config(text=mem_txt)
        self.fields["disk"].config(text=disk_txt)
        self.fields["uptime"].config(text=get_uptime())
        self.meters["mem_meter"].set_value(mem_ratio, fill_color=AMBER)

        self.fields["kernel"].config(text=os.uname().release)
        self.fields["res"].config(text=get_display_res())
        self.fields["audio"].config(text=get_audio_sink())
        self.fields["nanoleaf"].config(text="Connected (37FA:8202)" if usb_ok else "Not Detected", fg=MINT if usb_ok else STONE)

        self.after(3000, self.refresh)


if __name__ == "__main__":
    SysInfoApp().mainloop()
PYEOF
chmod +x /usr/local/bin/tv-sysinfo

# 9b. Redesigned 10-Foot Wi-Fi Manager with Rounded On-Screen Keyboard (/usr/local/bin/tv-wifi)
cat > /usr/local/bin/tv-wifi << 'PYEOF'
#!/usr/bin/env python3
import re
import subprocess
import sys
import threading
import tkinter as tk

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

LOWER_ROWS = [
    list("1234567890"),
    list("qwertyuiop"),
    list("asdfghjkl-"),
    ["SHIFT"] + list("zxcvbnm") + ["DEL", "CLEAR"],
    ["SPACE", "SHOW/HIDE", "CONNECT", "CANCEL"],
]

UPPER_ROWS = [
    list("!@#$%^&*()"),
    list("QWERTYUIOP"),
    list("ASDFGHJKL_"),
    ["SHIFT"] + list("ZXCVBNM") + ["DEL", "CLEAR"],
    ["SPACE", "SHOW/HIDE", "CONNECT", "CANCEL"],
]


def run_cmd(args):
    try:
        return subprocess.check_output(args, stderr=subprocess.STDOUT, text=True)
    except subprocess.CalledProcessError as e:
        return e.output or ""
    except Exception:
        return ""


class WifiTVApp(tk.Tk):
    def __init__(self):
        super().__init__()
        self.title("Wireless Network Setup")
        self.configure(bg=BG_CANVAS)
        self.attributes("-fullscreen", True)
        self.bind("<Alt-F4>", lambda e: self.destroy())

        self.mode = "list"
        self.items = []
        self.list_idx = 0
        self.selected_ssid = ""
        self.password = ""
        self.shift = False
        self.show_pw = False
        self.osk_r = 1
        self.osk_c = 0

        top = tk.Frame(self, bg=BG_CANVAS)
        top.pack(fill="x", padx=56, pady=(34, 12))

        left_h = tk.Frame(top, bg=BG_CANVAS)
        left_h.pack(side="left")
        tk.Label(left_h, text="WIRELESS INTERFACE (WLAN0)", font=("DejaVu Sans", 13, "bold"), fg=AMBER, bg=BG_CANVAS).pack(anchor="w")
        tk.Label(left_h, text="Wi-Fi Networks", font=("DejaVu Sans", 30, "bold"), fg=IVORY, bg=BG_CANVAS).pack(anchor="w")

        self.status_badge = PillBadge(top, text="Checking Wi-Fi...", fg=STONE, bg=BG_CARD)
        self.status_badge.pack(side="right")

        self.hint_lbl = tk.Label(
            self, text="Up/Down: Select Network   |   OK: Choose   |   Back: Return",
            font=("DejaVu Sans", 14), fg=STONE, bg=BG_CANVAS,
        )
        self.hint_lbl.pack(anchor="w", padx=56, pady=(0, 14))

        self.body = tk.Frame(self, bg=BG_CANVAS)
        self.body.pack(fill="both", expand=True, padx=56, pady=(0, 34))

        self.bind("<Up>", self.on_up)
        self.bind("<Down>", self.on_down)
        self.bind("<Left>", self.on_left)
        self.bind("<Right>", self.on_right)
        self.bind("<Return>", self.on_enter)
        self.bind("<Escape>", self.on_back)
        self.bind("<Key>", self.on_raw_key)

        self.update_status()
        self.scan_networks()

    def update_status(self):
        link = run_cmd(["/usr/sbin/iw", "dev", "wlan0", "link"])
        ip_out = run_cmd(["/usr/sbin/ip", "-4", "-o", "addr", "show", "wlan0"])
        ip_m = re.search(r"inet\s+([0-9.]+)", ip_out)
        if "Connected to" in link:
            ssid_m = re.search(r"SSID:\s*(.+)", link)
            ssid = ssid_m.group(1).strip() if ssid_m else "Connected"
            ip_txt = ip_m.group(1) if ip_m else "DHCP..."
            self.status_badge.set_badge(f"Connected: {ssid} ({ip_txt})", fg=BG_CANVAS, bg=MINT, border=MINT)
        else:
            self.status_badge.set_badge("Not Connected", fg=STONE, bg=BG_CARD, border=BORDER_SUB)

    def scan_networks(self):
        self.show_message("Scanning 2.4 GHz & 5 GHz Wi-Fi channels...")
        def worker():
            run_cmd(["sudo", "/usr/sbin/rfkill", "unblock", "wifi"])
            run_cmd(["sudo", "/usr/sbin/ip", "link", "set", "wlan0", "up"])
            raw = run_cmd(["sudo", "/usr/sbin/iw", "dev", "wlan0", "scan"])
            found = {}
            cur_sig = -100
            for line in raw.splitlines():
                s_m = re.search(r"signal:\s*(-?\d+)", line)
                if s_m:
                    cur_sig = int(s_m.group(1))
                ssid_m = re.search(r"SSID:\s*(.+)", line)
                if ssid_m:
                    ssid = ssid_m.group(1).strip()
                    if ssid and "\\x00" not in ssid:
                        if ssid not in found or cur_sig > found[ssid]:
                            found[ssid] = cur_sig
            sorted_nets = sorted(found.items(), key=lambda x: x[1], reverse=True)
            self.after(0, lambda: self.render_network_list(sorted_nets))
        threading.Thread(target=worker, daemon=True).start()

    def show_message(self, text, color=IVORY):
        for w in self.body.winfo_children():
            w.destroy()
        card = RoundedCard(self.body, radius=24, bg_color=BG_CARD, pad_x=36, pad_y=36)
        card.pack(fill="both", expand=True)
        tk.Label(card.inner, text=text, font=("DejaVu Sans", 21, "bold"), fg=color, bg=BG_CARD, wraplength=1000).pack(expand=True, pady=120)

    def render_network_list(self, sorted_nets):
        self.mode = "list"
        self.hint_lbl.config(text="Up/Down: Select Network   |   OK: Connect   |   Back: Close")
        self.items = [("__RESCAN__", "Rescan Available Networks", None)]
        for ssid, dbm in sorted_nets[:9]:
            pct = max(0, min(100, 2 * (dbm + 100)))
            self.items.append((ssid, ssid, pct))
        self.items.append(("__DISCONNECT__", "Disconnect Wi-Fi", None))
        self.items.append(("__CLOSE__", "Close  (Back)", None))
        if self.list_idx >= len(self.items):
            self.list_idx = 0
        self.redraw_list()

    def redraw_list(self):
        for w in self.body.winfo_children():
            w.destroy()
        for idx, (_, label, pct) in enumerate(self.items):
            active = (idx == self.list_idx)
            row_bg = BG_FOCUS if active else BG_CARD
            row_border = AMBER if active else BORDER_SUB
            card = RoundedCard(self.body, radius=16, bg_color=row_bg, border_color=row_border, border_width=2 if active else 1, pad_x=24, pad_y=11)
            card.pack(fill="x", pady=4)
            tk.Label(card.inner, text=label, font=("DejaVu Sans", 18, "bold" if active else "normal"), fg=AMBER_SOFT if active else IVORY, bg=row_bg).pack(side="left")
            if pct is not None:
                box = tk.Frame(card.inner, bg=row_bg)
                box.pack(side="right")
                m = RoundedMeter(box, value=pct / 100.0, fill_color=MINT if pct >= 55 else AMBER, track_color=BG_ELEVATED, parent_bg=row_bg, height=12)
                m.configure(width=130)
                m.pack(side="left", padx=(0, 12))
                tk.Label(box, text=f"{pct}%", font=("DejaVu Sans", 15, "bold"), fg=IVORY, bg=row_bg, width=5, anchor="e").pack(side="right")

    def open_osk(self, ssid):
        self.mode = "osk"
        self.selected_ssid = ssid
        self.password = ""
        self.shift = False
        self.show_pw = False
        self.osk_r = 1
        self.osk_c = 0
        self.hint_lbl.config(text="Arrows: Move Key   |   OK: Press Key   |   Physical Keyboard Supported   |   Back: Cancel")
        self.redraw_osk()

    def redraw_osk(self):
        for w in self.body.winfo_children():
            w.destroy()

        info = RoundedCard(self.body, radius=20, bg_color=BG_CARD, border_color=AMBER, border_width=1.5, pad_x=26, pad_y=16)
        info.pack(fill="x", pady=(0, 16))
        tk.Label(info.inner, text=f"SSID:  {self.selected_ssid}", font=("DejaVu Sans", 19, "bold"), fg=AMBER, bg=BG_CARD).pack(anchor="w")

        disp_pw = self.password if self.show_pw else ("â€¢" * len(self.password))
        if not disp_pw:
            disp_pw = "(Empty for open network, or enter WPA2/WPA3 passphrase)"
        tk.Label(info.inner, text=f"Passphrase:  {disp_pw}", font=("DejaVu Sans", 18, "bold"), fg=IVORY if self.password else STONE, bg=BG_CARD).pack(anchor="w", pady=(8, 0))

        rows = UPPER_ROWS if self.shift else LOWER_ROWS
        kb_canvas = tk.Canvas(self.body, bg=BG_CANVAS, highlightthickness=0, bd=0)
        kb_canvas.pack(fill="both", expand=True)

        def render_keys(_=None):
            kb_canvas.delete("all")
            w = max(600, kb_canvas.winfo_width())
            h = max(280, kb_canvas.winfo_height())
            row_h = (h - (len(rows) - 1) * 10) / float(len(rows))
            for r_idx, row in enumerate(rows):
                y1 = r_idx * (row_h + 10)
                y2 = y1 + row_h
                key_w = (w - (len(row) - 1) * 10) / float(len(row))
                for c_idx, key in enumerate(row):
                    x1 = c_idx * (key_w + 10)
                    x2 = x1 + key_w
                    active = (r_idx == self.osk_r and c_idx == self.osk_c)
                    if active:
                        fill, outline, fg = AMBER, IVORY, BG_CANVAS
                    elif key == "CONNECT":
                        fill, outline, fg = BG_FOCUS, MINT, MINT
                    else:
                        fill, outline, fg = BG_CARD, BORDER_SUB, IVORY
                    draw_rounded_rect(kb_canvas, x1 + 1, y1 + 1, x2 - 1, y2 - 1, r=14, fill=fill, outline=outline, width=2 if active else 1)
                    kb_canvas.create_text((x1 + x2) / 2.0, (y1 + y2) / 2.0, text=key, fill=fg, font=("DejaVu Sans", 16, "bold"))

        kb_canvas.bind("<Configure>", render_keys)

    def trigger_osk_key(self, key):
        if key == "SHIFT":
            self.shift = not self.shift
        elif key == "DEL":
            self.password = self.password[:-1]
        elif key == "CLEAR":
            self.password = ""
        elif key == "SPACE":
            self.password += " "
        elif key == "SHOW/HIDE":
            self.show_pw = not self.show_pw
        elif key == "CANCEL":
            self.scan_networks()
            return
        elif key == "CONNECT":
            self.connect_wifi(self.selected_ssid, self.password)
            return
        else:
            self.password += key
        self.redraw_osk()

    def connect_wifi(self, ssid, psk):
        self.mode = "busy"
        self.show_message(f"Authenticating '{ssid}' and requesting DHCP lease...", color=AMBER)
        def worker():
            out = run_cmd(["sudo", "/usr/local/sbin/tv-wifi-apply", "connect", ssid, psk])
            self.after(0, lambda: self.finish_connect(out))
        threading.Thread(target=worker, daemon=True).start()

    def finish_connect(self, out=""):
        self.update_status()
        link = run_cmd(["/usr/sbin/iw", "dev", "wlan0", "link"])
        if "Connected to" in link:
            self.mode = "list"
            self.items = [
                ("__RESCAN__", "Rescan Available Networks", None),
                ("__DISCONNECT__", "Disconnect Wi-Fi", None),
                ("__CLOSE__", "Close  (Back)", None),
            ]
            self.list_idx = 2
            self.redraw_list()
        else:
            err_msg = out.strip().splitlines()[-1] if out.strip() else "Connection failed."
            self.show_message(f"{err_msg}\n\nPress Back to return to network list.", color=CORAL)
            self.mode = "error"

    def on_up(self, _):
        if self.mode == "list":
            self.list_idx = (self.list_idx - 1) % len(self.items)
            self.redraw_list()
        elif self.mode == "osk":
            rows = UPPER_ROWS if self.shift else LOWER_ROWS
            self.osk_r = (self.osk_r - 1) % len(rows)
            self.osk_c = min(self.osk_c, len(rows[self.osk_r]) - 1)
            self.redraw_osk()

    def on_down(self, _):
        if self.mode == "list":
            self.list_idx = (self.list_idx + 1) % len(self.items)
            self.redraw_list()
        elif self.mode == "osk":
            rows = UPPER_ROWS if self.shift else LOWER_ROWS
            self.osk_r = (self.osk_r + 1) % len(rows)
            self.osk_c = min(self.osk_c, len(rows[self.osk_r]) - 1)
            self.redraw_osk()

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
            if code == "__RESCAN__":
                self.scan_networks()
            elif code == "__DISCONNECT__":
                self.mode = "busy"
                self.show_message("Disconnecting Wi-Fi...")
                threading.Thread(target=lambda: (run_cmd(["sudo", "/usr/local/sbin/tv-wifi-apply", "disconnect"]), self.after(0, self.finish_connect)), daemon=True).start()
            elif code == "__CLOSE__":
                self.destroy()
            else:
                self.open_osk(code)
        elif self.mode == "osk":
            rows = UPPER_ROWS if self.shift else LOWER_ROWS
            self.trigger_osk_key(rows[self.osk_r][self.osk_c])

    def on_back(self, _):
        if self.mode in ("osk", "error"):
            self.scan_networks()
        elif self.mode == "list":
            self.destroy()

    def on_raw_key(self, event):
        if self.mode != "osk":
            return
        if event.keysym == "BackSpace":
            self.password = self.password[:-1]
            self.redraw_osk()
        elif event.char and len(event.char) == 1 and 32 <= ord(event.char) <= 126:
            self.password += event.char
            self.redraw_osk()


if __name__ == "__main__":
    WifiTVApp().mainloop()
PYEOF
chmod +x /usr/local/bin/tv-wifi

# 9c. Redesigned 10-Foot Audio & Display Controls (/usr/local/bin/tv-av-settings)
cat > /usr/local/bin/tv-av-settings << 'PYEOF'
#!/usr/bin/env python3
import re
import subprocess
import sys
import threading
import tkinter as tk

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
)


def cmd(args):
    try:
        return subprocess.check_output(args, stderr=subprocess.DEVNULL, text=True).strip()
    except Exception:
        return ""


class AVSettingsApp(tk.Tk):
    def __init__(self):
        super().__init__()
        self.title("Audio & Display Controls")
        self.configure(bg=BG_CANVAS)
        self.attributes("-fullscreen", True)
        self.bind("<Escape>", lambda e: self.destroy())
        self.bind("<Alt-F4>", lambda e: self.destroy())

        self.idx = 0
        self.options = [
            ("vol", "Master HDMI Output Volume  (Left / Right)"),
            ("mute", "Toggle Mute / Unmute"),
            ("test_audio", "Test HDMI Stereo Channels (Left / Right)"),
            ("restart_ui", "Reload TV Launcher & Nanoleaf Session"),
            ("close", "Close  (Back)"),
        ]

        header = tk.Frame(self, bg=BG_CANVAS)
        header.pack(fill="x", padx=56, pady=(36, 14))

        left_h = tk.Frame(header, bg=BG_CANVAS)
        left_h.pack(side="left")
        tk.Label(left_h, text="PIPEWIRE & X11 OUTPUT", font=("DejaVu Sans", 13, "bold"), fg=AMBER, bg=BG_CANVAS).pack(anchor="w")
        tk.Label(left_h, text="Audio & Display Controls", font=("DejaVu Sans", 30, "bold"), fg=IVORY, bg=BG_CANVAS).pack(anchor="w")

        self.vol_badge = PillBadge(header, text="Volume: 100%", fg=BG_CANVAS, bg=MINT, border=MINT)
        self.vol_badge.pack(side="right")

        self.msg_lbl = tk.Label(self, text="Up/Down: Select   |   Left/Right: Adjust   |   OK: Run   |   Back: Close", font=("DejaVu Sans", 15), fg=STONE, bg=BG_CANVAS)
        self.msg_lbl.pack(anchor="w", padx=56, pady=(0, 18))

        self.list_frame = tk.Frame(self, bg=BG_CANVAS)
        self.list_frame.pack(fill="both", expand=True, padx=56, pady=(0, 36))

        self.bind("<Up>", self.on_up)
        self.bind("<Down>", self.on_down)
        self.bind("<Left>", self.on_left)
        self.bind("<Right>", self.on_right)
        self.bind("<Return>", self.on_enter)

        self.vol_pct = 100
        self.muted = False
        self.refresh_vol()
        self.render()

    def refresh_vol(self):
        vol_out = cmd(["pactl", "get-sink-volume", "@DEFAULT_SINK@"])
        mute_out = cmd(["pactl", "get-sink-mute", "@DEFAULT_SINK@"])
        m = re.search(r"(\d+)%", vol_out)
        self.vol_pct = int(m.group(1)) if m else 100
        self.muted = "yes" in mute_out.lower()
        if self.muted:
            self.vol_badge.set_badge(f"Volume: {self.vol_pct}% (MUTED)", fg=BG_CANVAS, bg=CORAL, border=CORAL)
        else:
            self.vol_badge.set_badge(f"Volume: {self.vol_pct}%", fg=BG_CANVAS, bg=MINT, border=MINT)

    def render(self):
        for w in self.list_frame.winfo_children():
            w.destroy()
        for i, (code, label) in enumerate(self.options):
            active = (i == self.idx)
            row_bg = BG_FOCUS if active else BG_CARD
            row_border = AMBER if active else BORDER_SUB
            card = RoundedCard(self.list_frame, radius=18, bg_color=row_bg, border_color=row_border, border_width=2 if active else 1, pad_x=26, pad_y=16)
            card.pack(fill="x", pady=7)
            tk.Label(card.inner, text=label, font=("DejaVu Sans", 19, "bold" if active else "normal"), fg=AMBER_SOFT if active else IVORY, bg=row_bg).pack(side="left")

            if code == "vol":
                box = tk.Frame(card.inner, bg=row_bg)
                box.pack(side="right")
                m = RoundedMeter(box, value=min(1.0, self.vol_pct / 100.0), fill_color=CORAL if self.muted else AMBER, track_color=BG_ELEVATED, parent_bg=row_bg, height=14)
                m.configure(width=200)
                m.pack(side="left", padx=(0, 14))
                tk.Label(box, text=f"{self.vol_pct}%", font=("DejaVu Sans", 18, "bold"), fg=IVORY, bg=row_bg, width=5, anchor="e").pack(side="right")

    def on_up(self, _):
        self.idx = (self.idx - 1) % len(self.options)
        self.render()

    def on_down(self, _):
        self.idx = (self.idx + 1) % len(self.options)
        self.render()

    def on_left(self, _):
        if self.options[self.idx][0] == "vol":
            cmd(["pactl", "set-sink-volume", "@DEFAULT_SINK@", "-5%"])
            self.refresh_vol()
            self.render()

    def on_right(self, _):
        if self.options[self.idx][0] == "vol":
            cmd(["pactl", "set-sink-mute", "@DEFAULT_SINK@", "0"])
            cmd(["pactl", "set-sink-volume", "@DEFAULT_SINK@", "+5%"])
            self.refresh_vol()
            self.render()

    def on_enter(self, _):
        code, _ = self.options[self.idx]
        if code == "vol":
            cmd(["pactl", "set-sink-mute", "@DEFAULT_SINK@", "0"])
            cmd(["pactl", "set-sink-volume", "@DEFAULT_SINK@", "+10%"])
            self.refresh_vol()
            self.render()
        elif code == "mute":
            cmd(["pactl", "set-sink-mute", "@DEFAULT_SINK@", "toggle"])
            self.refresh_vol()
            self.render()
        elif code == "test_audio":
            self.msg_lbl.config(text="Playing Left / Right HDMI speaker test...", fg=MINT)
            threading.Thread(target=lambda: (cmd(["speaker-test", "-c", "2", "-t", "wav", "-l", "1"]), self.after(0, lambda: self.msg_lbl.config(text="Speaker test finished.", fg=STONE))), daemon=True).start()
        elif code == "restart_ui":
            subprocess.Popen(["sudo", "/usr/bin/systemctl", "restart", "getty@tty1"])
        elif code == "close":
            self.destroy()


if __name__ == "__main__":
    AVSettingsApp().mainloop()
PYEOF
chmod +x /usr/local/bin/tv-av-settings
