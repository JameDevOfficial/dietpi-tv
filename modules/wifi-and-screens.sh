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
        self.bind("<Escape>", lambda _event: self.destroy())
        self.bind("<Alt-F4>", lambda _event: self.destroy())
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
            ("bass", "Bass / low", "Low-frequency tone · if supported"),
            ("treble", "Treble / high", "High-frequency tone · if supported"),
            ("mute", "Mute output", "Toggle sound on or off"),
            ("output", "Output device", "Choose the default audio output"),
            ("test_audio", "Stereo channel test", "Play a left / right speaker test"),
            ("restart_ui", "Restart TV session", "Reload launcher and Nanoleaf session"),
            ("close", "Done", "Return to the launcher"),
        ]
        self.vol_pct = 100
        self.left_pct = 100
        self.right_pct = 100
        self.balance = 0
        self.muted = False
        self.sinks = []
        self.sink = "@DEFAULT_SINK@"
        self.tone_controls = {}
        self.tone_values = {"bass": None, "treble": None}
        self._discover_tone_controls()

        header = tk.Frame(self, bg=BG_CANVAS)
        header.pack(fill="x", padx=56, pady=(32, 14))
        title_block = tk.Frame(header, bg=BG_CANVAS)
        title_block.pack(side="left")
        tk.Label(title_block, text="FLEXOS  /  SOUND STUDIO", font=("DejaVu Sans", 13, "bold"), fg=AMBER, bg=BG_CANVAS).pack(anchor="w")
        tk.Label(title_block, text="Audio & Quick Settings", font=("DejaVu Sans", 30, "bold"), fg=IVORY, bg=BG_CANVAS).pack(anchor="w")
        self.vol_badge = PillBadge(header, text="OUTPUT  ·  100%", fg=BG_CANVAS, bg=MINT, border=MINT)
        self.vol_badge.pack(side="right", pady=10)

        self.msg_lbl = tk.Label(self, text="▲ ▼ Select   ·   ◀ ▶ Adjust   ·   OK Run   ·   BACK Close", font=("DejaVu Sans", 14, "bold"), fg=STONE, bg=BG_CANVAS)
        self.msg_lbl.pack(anchor="w", padx=56, pady=(0, 14))
        self.list_frame = tk.Frame(self, bg=BG_CANVAS)
        self.list_frame.pack(fill="both", expand=True, padx=56, pady=(0, 18))
        self.refresh_audio()
        self.render()

    @staticmethod
    def _run(args):
        try:
            return subprocess.run(args, check=False, capture_output=True, text=True, timeout=3)
        except (OSError, subprocess.SubprocessError):
            return None

    @classmethod
    def _output(cls, args):
        result = cls._run(args)
        return result.stdout.strip() if result and result.returncode == 0 else ""

    def _discover_tone_controls(self):
        available = self._output(["amixer", "scontrols"])
        for key, candidates in (("bass", ("Bass", "Low")), ("treble", ("Treble", "High"))):
            for candidate in candidates:
                if re.search(r"Simple mixer control ['\"]" + re.escape(candidate) + r"['\"]", available, re.I):
                    self.tone_controls[key] = candidate
                    break

    def _read_tone(self, key):
        control = self.tone_controls.get(key)
        if not control:
            return None
        output = self._output(["amixer", "sget", control])
        match = re.search(r"\[(\d+)%\]", output)
        return int(match.group(1)) if match else None

    def refresh_audio(self):
        volume = self._output(["pactl", "get-sink-volume", self.sink])
        levels = [int(value) for value in re.findall(r"(\d+)%", volume)]
        self.left_pct = levels[0] if levels else 100
        self.right_pct = levels[1] if len(levels) > 1 else self.left_pct
        self.vol_pct = max(self.left_pct, self.right_pct)
        self.balance = max(-100, min(100, round(100 * (self.right_pct - self.left_pct) / self.vol_pct))) if self.vol_pct else 0
        mute = self._output(["pactl", "get-sink-mute", self.sink])
        self.muted = "yes" in mute.lower()
        self.tone_values = {key: self._read_tone(key) for key in ("bass", "treble")}
        sink = self._output(["pactl", "get-default-sink"])
        self.sink = sink or self.sink
        self.sinks = [line.split("\t", 2)[1] for line in self._output(["pactl", "list", "short", "sinks"]).splitlines() if len(line.split("\t", 2)) > 1]
        self.vol_badge.set_badge(
            f"{'MUTED  ·  ' if self.muted else 'OUTPUT  ·  '}{self.vol_pct}%",
            fg=BG_CANVAS, bg=CORAL if self.muted else MINT, border=CORAL if self.muted else MINT,
        )

    def _set_channels(self):
        master = max(0, min(100, self.vol_pct))
        if self.balance < 0:
            left, right = master, round(master * (100 + self.balance) / 100)
        else:
            left, right = round(master * (100 - self.balance) / 100), master
        self._run(["pactl", "set-sink-volume", self.sink, f"{left}%", f"{right}%"])
        self.left_pct, self.right_pct = left, right

    def render(self):
        for widget in self.list_frame.winfo_children():
            widget.destroy()
        self.list_frame.grid_columnconfigure(0, weight=3, uniform="settings")
        self.list_frame.grid_columnconfigure(1, weight=2, uniform="settings")
        audio = RoundedCard(self.list_frame, radius=24, bg_color=BG_CARD, border_color=BORDER_SUB, pad_x=24, pad_y=20)
        audio.grid(row=0, column=0, sticky="nsew", padx=(0, 10))
        tk.Label(audio.inner, text="SOUND", font=("DejaVu Sans", 12, "bold"), fg=AMBER, bg=BG_CARD).pack(anchor="w")
        tk.Label(audio.inner, text="Tune your listening experience", font=("DejaVu Sans", 18, "bold"), fg=IVORY, bg=BG_CARD).pack(anchor="w", pady=(3, 12))
        for index, (code, label, detail) in enumerate(self.options[:4]):
            active = index == self.idx
            row_bg = BG_FOCUS if active else BG_CARD
            row = tk.Frame(audio.inner, bg=row_bg, highlightthickness=1, highlightbackground=AMBER if active else BORDER_SUB, padx=12, pady=8)
            row.pack(fill="x", pady=4)
            copy = tk.Frame(row, bg=row_bg)
            copy.pack(side="left", fill="x", expand=True)
            tk.Label(copy, text=label, font=("DejaVu Sans", 15, "bold" if active else "normal"), fg=AMBER_SOFT if active else IVORY, bg=row_bg).pack(anchor="w")
            tk.Label(copy, text=detail, font=("DejaVu Sans", 10), fg=STONE, bg=row_bg).pack(anchor="w", pady=(2, 0))
            value = self._control_value(code)
            tk.Label(row, text=value, font=("DejaVu Sans", 16, "bold"), fg=CORAL if value == "Unavailable" else IVORY, bg=row_bg, width=13, anchor="e").pack(side="right", padx=(8, 2))
            if code in ("vol", "bass", "treble") and value != "Unavailable":
                amount = self.vol_pct if code == "vol" else (self.tone_values.get(code) or 0)
                meter = RoundedMeter(row, value=amount / 100, fill_color=AMBER, track_color=BG_ELEVATED, parent_bg=row_bg, height=10)
                meter.configure(width=100)
                meter.pack(side="right", padx=(6, 0))

        side = RoundedCard(self.list_frame, radius=24, bg_color=BG_CARD, border_color=BORDER_SUB, pad_x=22, pad_y=20)
        side.grid(row=0, column=1, sticky="nsew", padx=(10, 0))
        tk.Label(side.inner, text="OUTPUT & TOOLS", font=("DejaVu Sans", 12, "bold"), fg=AMBER, bg=BG_CARD).pack(anchor="w")
        tk.Label(side.inner, text="Stereo channels", font=("DejaVu Sans", 18, "bold"), fg=IVORY, bg=BG_CARD).pack(anchor="w", pady=(3, 10))
        for label, value in (("LEFT", self.left_pct), ("RIGHT", self.right_pct)):
            line = tk.Frame(side.inner, bg=BG_CARD)
            line.pack(fill="x", pady=5)
            tk.Label(line, text=label, font=("DejaVu Sans", 11, "bold"), fg=STONE, bg=BG_CARD, width=7, anchor="w").pack(side="left")
            RoundedMeter(line, value=min(1, value / 100), fill_color=AMBER, track_color=BG_ELEVATED, parent_bg=BG_CARD, height=12).pack(side="left", fill="x", expand=True, padx=8)
            tk.Label(line, text=f"{value}%", font=("DejaVu Sans", 12, "bold"), fg=IVORY, bg=BG_CARD, width=5, anchor="e").pack(side="right")
        tk.Frame(side.inner, bg=BORDER_SUB, height=1).pack(fill="x", pady=12)
        self._action_row(side.inner, 4, "Mute", "Unmute" if self.muted else "On")
        self._action_row(side.inner, 5, "Output device", self.sink.split(".")[-1][:22] if self.sink else "Unavailable")
        self._action_row(side.inner, 6, "Stereo speaker test", "Press OK to play")
        self._action_row(side.inner, 7, "Restart TV session", "Press OK to restart")
        self._action_row(side.inner, 8, "Done", "Return to launcher")

    def _control_value(self, code):
        if code == "vol":
            return f"{self.vol_pct}%"
        if code == "balance":
            return "CENTER" if abs(self.balance) < 3 else f"{'R' if self.balance > 0 else 'L'} {abs(self.balance)}%"
        if code in ("bass", "treble"):
            value = self.tone_values.get(code)
            return f"{value}%" if value is not None else "Unavailable"
        return ""

    def _action_row(self, parent, index, label, value):
        active = index == self.idx
        bg = BG_FOCUS if active else BG_CARD
        row = tk.Frame(parent, bg=bg, highlightthickness=1, highlightbackground=AMBER if active else BORDER_SUB, padx=10, pady=8)
        row.pack(fill="x", pady=4)
        tk.Label(row, text=label, font=("DejaVu Sans", 12, "bold" if active else "normal"), fg=AMBER_SOFT if active else IVORY, bg=bg).pack(side="left")
        tk.Label(row, text=value, font=("DejaVu Sans", 10), fg=STONE, bg=bg).pack(side="right", padx=(8, 0))

    def on_up(self, _event):
        self.idx = (self.idx - 1) % len(self.options)
        self.render()
        return "break"

    def on_down(self, _event):
        self.idx = (self.idx + 1) % len(self.options)
        self.render()
        return "break"

    def on_left(self, _event):
        self.adjust(-1)
        return "break"

    def on_right(self, _event):
        self.adjust(1)
        return "break"

    def adjust(self, direction):
        code = self.options[self.idx][0]
        if code == "vol":
            self.vol_pct = max(0, min(100, self.vol_pct + direction * 5))
            self._set_channels()
        elif code == "balance":
            self.balance = max(-100, min(100, self.balance + direction * 5))
            self._set_channels()
        elif code in self.tone_controls:
            self._run(["amixer", "sset", self.tone_controls[code], f"5%{'+' if direction > 0 else '-'}"])
        elif code == "output":
            self.cycle_output(direction)
            return
        else:
            return
        self.refresh_audio()
        self.render()

    def cycle_output(self, direction):
        if not self.sinks:
            self.msg_lbl.config(text="No audio outputs found", fg=CORAL)
            return
        current = self.sinks.index(self.sink) if self.sink in self.sinks else 0
        self.sink = self.sinks[(current + direction) % len(self.sinks)]
        self._run(["pactl", "set-default-sink", self.sink])
        for line in self._output(["pactl", "list", "short", "sink-inputs"]).splitlines():
            fields = line.split("\t")
            if fields:
                self._run(["pactl", "move-sink-input", fields[0], self.sink])
        self.refresh_audio()
        self.render()

    def on_enter(self, _event):
        code = self.options[self.idx][0]
        if code == "mute":
            self._run(["pactl", "set-sink-mute", self.sink, "toggle"])
        elif code == "output":
            self.cycle_output(1)
            return "break"
        elif code == "test_audio":
            self.msg_lbl.config(text="Playing left and right channel test…", fg=MINT)
            def play_test():
                self._run(["speaker-test", "-c", "2", "-t", "wav", "-l", "1"])
                self.after(0, lambda: self.msg_lbl.config(text="Stereo test finished · select another control", fg=STONE))
            threading.Thread(target=play_test, daemon=True).start()
        elif code == "restart_ui":
            subprocess.Popen(["sudo", "/usr/bin/systemctl", "restart", "getty@tty1"])
            self.destroy()
        elif code == "close":
            self.destroy()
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
