#!/usr/bin/env bash
set -Eeuo pipefail

SCRIPT_PATH="$(realpath "$0")"
LOG_FILE="/var/log/dietpi-tv-setup.log"
DIAG_FILE="/tmp/dietpi-tv-diagnostic.txt"
NON_INTERACTIVE=false

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
CYAN='\033[0;36m'
NC='\033[0m'

log()  { echo -e "${BLUE}[INFO]${NC} $*" | tee -a "$LOG_FILE"; }
ok()   { echo -e "${GREEN}[OK]${NC}   $*" | tee -a "$LOG_FILE"; }
skip() { echo -e "${CYAN}[SKIP]${NC} $*" | tee -a "$LOG_FILE"; }
warn() { echo -e "${YELLOW}[WARN]${NC} $*" | tee -a "$LOG_FILE"; }
err()  { echo -e "${RED}[ERR]${NC}  $*" | tee -a "$LOG_FILE" >&2; }

generate_diagnostic_report() {
    local target_user="${TARGET_USER:-dietpi}"
    local target_home
    local target_uid
    target_home=$(eval echo "~$target_user" 2>/dev/null || echo "/home/$target_user")
    target_uid=$(id -u "$target_user" 2>/dev/null || echo "1000")

    {
        echo "==================== DIETPI TV DIAGNOSTIC REPORT ===================="
        echo "Timestamp: $(date -Iseconds)"
        echo "--- SYSTEM & AUDIO ---"
        uname -a || true
        cat /boot/dietpi/.version 2>/dev/null || cat /etc/os-release || true
        ls -la /dev/dri /dev/snd "/run/user/${target_uid}" 2>&1 || true
        aplay -l 2>&1 || true
        sudo -u "$target_user" XDG_RUNTIME_DIR="/run/user/${target_uid}" pactl info 2>&1 | grep -E 'Server Name|Default Sink' || true
        grep -E 'vc4|kms|audio' /boot/firmware/config.txt /boot/config.txt 2>/dev/null || true

        echo -e "\n--- DISPLAY & X11 ---"
        XAUTHORITY="$target_home/.Xauthority" DISPLAY=:0 xrandr 2>&1 || true
        cat /etc/X11/Xwrapper.config /etc/X11/xorg.conf.d/99-vc4.conf 2>&1 || true
        cat "$target_home/.Xresources" "$target_home/.xinitrc" 2>&1 || true
        grep -E '\(EE\)|\(WW\)|modeset|vc4' /var/log/Xorg.0.log "$target_home/.local/share/xorg/Xorg.0.log" 2>/dev/null | tail -n 30 || true

        echo -e "\n--- FLEX LAUNCHER ---"
        which flex-launcher 2>&1 || true
        cat "$target_home/.config/flex-launcher/config.ini" 2>&1 || true
        tail -n 30 "$target_home/.local/share/flex-launcher/flex-launcher.log" 2>/dev/null || true

        echo -e "\n--- APPS & CEC ---"
        dpkg -l | grep -E 'flex-launcher|vacuumtube|chromium|flatpak|openbox|picom|wmctrl|pipewire|libpam-systemd|cec-utils|xdotool' || true
        flatpak list 2>&1 || true
        flatpak override --system --show nl.jknaapen.fladder 2>&1 || true
        cat "$target_home/.var/app/nl.jknaapen.fladder/config/mpv/mpv.conf" 2>/dev/null || true
        pgrep -af 'Xorg|openbox|picom|pipewire|wireplumber|flex-launcher|cec-x11-bridge|VacuumTube|fladder|chromium' || true

        echo -e "\n--- RECENT SETUP LOG ---"
        tail -n 30 "$LOG_FILE" 2>/dev/null || true
        echo "====================================================================="
    } > "$DIAG_FILE"

    warn "Diagnostic report saved to: $DIAG_FILE"
    cat "$DIAG_FILE"
}

on_error() {
    local line="$1"
    local cmd="$2"
    local code="$3"
    err "Setup failed at line $line (exit code $code): $cmd"
    generate_diagnostic_report
    exit "$code"
}

trap 'on_error $LINENO "$BASH_COMMAND" $?' ERR

for arg in "$@"; do
    case "$arg" in
        --diagnose)
            generate_diagnostic_report
            exit 0
            ;;
        --non-interactive)
            NON_INTERACTIVE=true
            ;;
    esac
done

if [[ $EUID -ne 0 ]]; then
    err "Please run this script as root: sudo $0"
    exit 1
fi

mkdir -p "$(dirname "$LOG_FILE")"
: > "$LOG_FILE"

# Clean up any leftover LiMusic files from earlier runs
dpkg --purge limusic limusic:amd64 2>/dev/null || true
rm -rf /opt/limusic /usr/local/bin/launch-limusic

# --- 1. Configuration ---
DEFAULT_USER="dietpi"
if ! id "$DEFAULT_USER" &>/dev/null; then
    DEFAULT_USER=$(awk -F: '$3 >= 1000 && $3 < 60000 {print $1; exit}' /etc/passwd || echo "dietpi")
fi

if [[ "$NON_INTERACTIVE" == "false" ]]; then
    echo -e "${GREEN}=== DietPi TV Client Setup (1080p X11 + Flex Launcher + Jellyfin + YouTube + CEC) ===${NC}"
    read -rp "Linux user for the TV session [$DEFAULT_USER]: " INPUT_USER
    TARGET_USER="${INPUT_USER:-$DEFAULT_USER}"

    read -rp "Jellyfin Server URL (used only if Flatpak fallback runs) [http://localhost:8096]: " JELLYFIN_URL
    JELLYFIN_URL="${JELLYFIN_URL:-http://localhost:8096}"

    read -rp "Add Reboot & Power Off tiles to Flex Launcher? (y/n) [y]: " ADD_POWER
    ADD_POWER="${ADD_POWER:-y}"

    read -rp "Enable automatic boot straight into Flex Launcher on TTY1? (y/n) [y]: " ENABLE_AUTOSTART
    ENABLE_AUTOSTART="${ENABLE_AUTOSTART:-y}"
else
    TARGET_USER="$DEFAULT_USER"
    JELLYFIN_URL="http://localhost:8096"
    ADD_POWER="y"
    ENABLE_AUTOSTART="y"
fi

if ! id "$TARGET_USER" &>/dev/null; then
    log "Creating user $TARGET_USER..."
    useradd -m -s /bin/bash "$TARGET_USER"
fi
TARGET_HOME=$(eval echo "~$TARGET_USER")
TARGET_UID=$(id -u "$TARGET_USER")
rm -f "$TARGET_HOME/.config/flex-launcher/assets/icons/limusic.png"

# --- 2. Enable Raspberry Pi KMS GPU & HDMI Audio ---
CONFIG_TXT="/boot/firmware/config.txt"
[[ -f "$CONFIG_TXT" ]] || CONFIG_TXT="/boot/config.txt"
REBOOT_NEEDED=false

if [[ -f "$CONFIG_TXT" ]]; then
    if grep -Eq '^[[:space:]]*dtoverlay=vc4-kms-v3d$' "$CONFIG_TXT" \
       && ! grep -Eq '^[[:space:]]*dtparam=audio=off' "$CONFIG_TXT" \
       && ! grep -Eq 'vc4-kms-v3d,noaudio' "$CONFIG_TXT"; then
        skip "Boot GPU overlay (vc4-kms-v3d) and HDMI audio already enabled in $CONFIG_TXT."
    else
        log "Enabling vc4-kms-v3d (removing ,noaudio) and HDMI audio in $CONFIG_TXT..."
        cp -n "$CONFIG_TXT" "${CONFIG_TXT}.bak" 2>/dev/null || true
        sed -i 's/^[[:space:]]*dtoverlay=vc4-fkms-v3d/#dtoverlay=vc4-fkms-v3d/' "$CONFIG_TXT"
        sed -i 's/^[[:space:]]*dtparam=audio=off/#dtparam=audio=off/' "$CONFIG_TXT"
        sed -i 's/dtoverlay=vc4-kms-v3d,noaudio/dtoverlay=vc4-kms-v3d/g' "$CONFIG_TXT"
        sed -i 's/^[[:space:]]*#[[:space:]]*dtoverlay=vc4-kms-v3d/dtoverlay=vc4-kms-v3d/' "$CONFIG_TXT"
        grep -Eq '^[[:space:]]*dtoverlay=vc4-kms-v3d' "$CONFIG_TXT" || echo "dtoverlay=vc4-kms-v3d" >> "$CONFIG_TXT"
        REBOOT_NEEDED=true
        ok "HDMI audio enabled in $CONFIG_TXT (reboot required for kernel sound card activation)."
    fi
fi

# Remove legacy Broadcom ALSA overrides that break vc4-hdmi IEC958 audio routing
if [[ -f /etc/asound.conf || -f "$TARGET_HOME/.asoundrc" ]]; then
    rm -f /etc/asound.conf "$TARGET_HOME/.asoundrc"
    ok "Removed legacy ALSA config overrides so vc4-hdmi handles audio natively."
fi

# --- 3. Install Base Packages, PipeWire & logind Session Support (Skips if Installed) ---
REQUIRED_PKGS=(
    xorg xinit x11-xserver-utils xserver-xorg-legacy
    openbox obconf picom wmctrl unclutter dbus-x11
    libpam-systemd pipewire pipewire-pulse wireplumber pulseaudio-utils alsa-utils
    libgl1-mesa-dri mesa-va-drivers mesa-vulkan-drivers libgles2 libegl1
    libsdl2-2.0-0 libsdl2-image-2.0-0 libsdl2-ttf-2.0-0
    curl wget ca-certificates jq gnupg
    python3 python3-pil
    xdotool cec-utils
    flatpak chromium
)

MISSING_PKGS=()
for pkg in "${REQUIRED_PKGS[@]}"; do
    if ! dpkg-query -W -f='${Status}' "$pkg" 2>/dev/null | grep -q "install ok installed"; then
        MISSING_PKGS+=("$pkg")
    fi
done

if (( ${#MISSING_PKGS[@]} == 0 )); then
    skip "All base X11, Openbox, Picom, PipeWire audio, logind, GPU, Flatpak, and CEC packages are already installed."
else
    log "Installing missing packages: ${MISSING_PKGS[*]}..."
    export DEBIAN_FRONTEND=noninteractive
    apt-get update 2>&1 | tee -a "$LOG_FILE"
    apt-get install -y --no-install-recommends "${MISSING_PKGS[@]}" 2>&1 | tee -a "$LOG_FILE"
    REBOOT_NEEDED=true
    ok "Base, session, and audio packages installed."
fi

usermod -aG video,render,input,tty,audio "$TARGET_USER" 2>/dev/null || true

# Ensure /run/user/<uid> exists on boot for XDG_RUNTIME_DIR and PipeWire sockets
TMPFILES_CONF="/etc/tmpfiles.d/dietpi-tv-runtime.conf"
EXPECTED_TMPFILES="d /run/user/${TARGET_UID} 0700 ${TARGET_USER} ${TARGET_USER} -"
if [[ -f "$TMPFILES_CONF" ]] && grep -Fxq "$EXPECTED_TMPFILES" "$TMPFILES_CONF"; then
    skip "Runtime directory tmpfiles rule already configured for $TARGET_USER."
else
    echo "$EXPECTED_TMPFILES" > "$TMPFILES_CONF"
    systemd-tmpfiles --create "$TMPFILES_CONF"
    ok "Configured /run/user/${TARGET_UID} runtime directory."
fi

if [[ -f /etc/X11/Xwrapper.config ]] && grep -q "allowed_users=anybody" /etc/X11/Xwrapper.config \
   && [[ -f /etc/X11/xorg.conf.d/99-vc4.conf ]] && grep -q 'MatchDriver "vc4"' /etc/X11/xorg.conf.d/99-vc4.conf; then
    skip "Xorg wrapper and Raspberry Pi 5 vc4 PrimaryGPU config already configured."
else
    cat > /etc/X11/Xwrapper.config << 'EOF'
allowed_users=anybody
needs_root_rights=yes
EOF
    mkdir -p /etc/X11/xorg.conf.d
    cat > /etc/X11/xorg.conf.d/99-vc4.conf << 'EOF'
Section "OutputClass"
    Identifier "vc4"
    MatchDriver "vc4"
    Driver "modesetting"
    Option "PrimaryGPU" "true"
EndSection
EOF
    ok "Xorg wrapper and vc4 PrimaryGPU config applied."
fi

TMP_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_DIR"' EXIT

# --- 4. Install Flex Launcher ---
if command -v flex-launcher >/dev/null 2>&1; then
    skip "Flex Launcher is already installed."
else
    log "Installing Flex Launcher (ARM64)..."
    FLEX_DEB_URL=$(curl -fsSL "https://api.github.com/repos/complexlogic/flex-launcher/releases/latest" \
        | jq -r '.assets[] | select(.name | test("arm64\\.deb$")) | .browser_download_url' | head -n 1 || true)
    [[ -n "$FLEX_DEB_URL" && "$FLEX_DEB_URL" != "null" ]] || FLEX_DEB_URL="https://github.com/complexlogic/flex-launcher/releases/download/v2.2/flex-launcher_2.2_arm64.deb"

    if wget -qO "$TMP_DIR/flex-launcher.deb" "$FLEX_DEB_URL" \
       && apt-get install -y "$TMP_DIR/flex-launcher.deb" 2>&1 | tee -a "$LOG_FILE"; then
        ok "Flex Launcher installed."
    else
        warn "Prebuilt package failed; building Flex Launcher from source..."
        apt-get install -y build-essential cmake git libsdl2-dev libsdl2-image-dev libsdl2-ttf-dev libinih-dev 2>&1 | tee -a "$LOG_FILE"
        git clone --depth 1 https://github.com/complexlogic/flex-launcher.git "$TMP_DIR/flex-src" 2>&1 | tee -a "$LOG_FILE"
        cmake -S "$TMP_DIR/flex-src" -B "$TMP_DIR/flex-src/build" -DCMAKE_BUILD_TYPE=Release -DRPI=1 -DCMAKE_INSTALL_PREFIX=/usr 2>&1 | tee -a "$LOG_FILE"
        cmake --build "$TMP_DIR/flex-src/build" -j"$(nproc)" 2>&1 | tee -a "$LOG_FILE"
        cmake --install "$TMP_DIR/flex-src/build" 2>&1 | tee -a "$LOG_FILE"
        ok "Flex Launcher built and installed."
    fi
fi

# --- 5. Install VacuumTube ---
if command -v vacuumtube >/dev/null 2>&1 || [[ -x /opt/VacuumTube/vacuumtube ]]; then
    skip "VacuumTube (YouTube Leanback client) is already installed."
else
    log "Installing VacuumTube (YouTube Leanback client)..."
    VT_DEB_URL=$(curl -fsSL "https://api.github.com/repos/shy1132/VacuumTube/releases/latest" \
        | jq -r '.assets[] | select(.name | test("VacuumTube-arm64\\.deb$")) | .browser_download_url' | head -n 1 || true)
    [[ -n "$VT_DEB_URL" && "$VT_DEB_URL" != "null" ]] || { err "Could not resolve VacuumTube-arm64.deb URL."; false; }
    wget -qO "$TMP_DIR/vacuumtube.deb" "$VT_DEB_URL"
    apt-get install -y "$TMP_DIR/vacuumtube.deb" 2>&1 | tee -a "$LOG_FILE"
    ok "VacuumTube installed."
fi

# --- 6. Install Fladder, Flatpak Permissions & mpv Video Scaling ---
if flatpak info nl.jknaapen.fladder >/dev/null 2>&1; then
    skip "Fladder (native Jellyfin client) is already installed."
else
    log "Installing Fladder (native Jellyfin client)..."
    flatpak remote-add --if-not-exists flathub https://dl.flathub.org/repo/flathub.flatpakrepo 2>&1 | tee -a "$LOG_FILE"
    flatpak install -y --noninteractive flathub nl.jknaapen.fladder 2>&1 | tee -a "$LOG_FILE" || warn "Fladder Flatpak unavailable; using Chromium fallback."
fi

if flatpak info nl.jknaapen.fladder >/dev/null 2>&1; then
    flatpak override --system --device=all --socket=pulseaudio --filesystem=xdg-run/pipewire-0 nl.jknaapen.fladder 2>/dev/null || true

    MPV_CONF_DIR="$TARGET_HOME/.var/app/nl.jknaapen.fladder/config/mpv"
    mkdir -p "$MPV_CONF_DIR"
    cat > "$MPV_CONF_DIR/mpv.conf" << 'EOF'
profile=fast
scale=spline36
cscale=bilinear
dscale=mitchell
deinterlace=auto
EOF
    ok "Fladder Flatpak audio, device access, and mpv anti-aliasing configured."
fi

# --- 7. Create Fullscreen & 1080p-Scaled Launch Wrappers ---
log "Updating application launch wrappers..."

cat > /usr/local/bin/launch-jellyfin << EOF
#!/usr/bin/env bash
export DISPLAY="\${DISPLAY:-:0}"
export XDG_RUNTIME_DIR="/run/user/\$(id -u)"
export GDK_SCALE=1

if flatpak info nl.jknaapen.fladder >/dev/null 2>&1; then
    (
        for _ in \$(seq 1 20); do
            if wmctrl -lx | grep -iq "fladder"; then
                sleep 0.5
                wmctrl -x -r "fladder" -b add,fullscreen 2>/dev/null || true
                break
            fi
            sleep 0.5
        done
    ) &
    exec flatpak run --socket=pulseaudio --filesystem=xdg-run/pipewire-0 --device=all nl.jknaapen.fladder "\$@"
else
    exec chromium --kiosk --start-fullscreen --force-device-scale-factor=1 --app="${JELLYFIN_URL}" --ozone-platform=x11 --enable-features=VaapiVideoDecoder --no-first-run --disable-infobars "\$@"
fi
EOF

cat > /usr/local/bin/launch-youtube << 'EOF'
#!/usr/bin/env bash
export DISPLAY="${DISPLAY:-:0}"
export XDG_RUNTIME_DIR="/run/user/$(id -u)"
if command -v vacuumtube >/dev/null 2>&1; then
    exec vacuumtube --start-fullscreen --fullscreen --no-window-decorations --force-device-scale-factor=1 --no-sandbox "$@"
elif [[ -x /opt/VacuumTube/vacuumtube ]]; then
    exec /opt/VacuumTube/vacuumtube --start-fullscreen --fullscreen --no-window-decorations --force-device-scale-factor=1 --no-sandbox "$@"
else
    exec chromium --kiosk --start-fullscreen --force-device-scale-factor=1 --app="https://www.youtube.com/tv" --user-agent="Mozilla/5.0 (SMART-TV; Linux; Tizen 6.0) AppleWebKit/537.36 (KHTML, like Gecko) SamsungBrowser/4.0 Chrome/85.0.4183.93 TV Safari/537.36" --ozone-platform=x11 --enable-features=VaapiVideoDecoder "$@"
fi
EOF
chmod +x /usr/local/bin/launch-jellyfin /usr/local/bin/launch-youtube

# --- 8. Configure Flex Launcher & Icons ---
log "Updating Flex Launcher configuration and icons..."
FLEX_CFG_DIR="$TARGET_HOME/.config/flex-launcher"
ICON_DIR="$FLEX_CFG_DIR/assets/icons"
mkdir -p "$FLEX_CFG_DIR" "$ICON_DIR" "$TARGET_HOME/.local/share/flex-launcher"

if [[ -d /usr/share/flex-launcher/assets && ! -d "$FLEX_CFG_DIR/assets/fonts" ]]; then
    cp -rn /usr/share/flex-launcher/assets/* "$FLEX_CFG_DIR/assets/" 2>/dev/null || true
fi

[[ -s "$ICON_DIR/jellyfin.png" ]] || curl -fsSL "https://raw.githubusercontent.com/jellyfin/jellyfin-ux/master/branding/SVG/icon-transparent.png" -o "$ICON_DIR/jellyfin.png" 2>/dev/null || true
[[ -s "$ICON_DIR/youtube.png" ]]  || curl -fsSL "https://upload.wikimedia.org/wikipedia/commons/thumb/0/09/YouTube_full-color_icon_%282017%29.svg/512px-YouTube_full-color_icon_%282017%29.svg.png" -o "$ICON_DIR/youtube.png" 2>/dev/null || true

python3 - "$ICON_DIR" << 'PYEOF'
import os, sys
from PIL import Image, ImageDraw

icon_dir = sys.argv[1]

def ensure_icon(path, bg_color, shape):
    valid = False
    if os.path.exists(path) and os.path.getsize(path) > 500:
        try:
            with Image.open(path) as im:
                im.verify()
            valid = True
        except Exception:
            valid = False
    if not valid:
        img = Image.new("RGBA", (256, 256), (0, 0, 0, 0))
        draw = ImageDraw.Draw(img)
        draw.rounded_rectangle([16, 16, 240, 240], radius=48, fill=bg_color)
        if shape == "youtube":
            draw.polygon([(104, 84), (104, 172), (176, 128)], fill=(255, 255, 255, 255))
        elif shape == "jellyfin":
            draw.polygon([(128, 56), (68, 184), (188, 184)], fill=(255, 255, 255, 255))
            draw.polygon([(128, 96), (96, 164), (160, 164)], fill=bg_color)
        elif shape == "reboot":
            draw.arc([72, 72, 184, 184], start=30, end=330, fill=(255, 255, 255, 255), width=18)
        elif shape == "power":
            draw.arc([72, 72, 184, 184], start=310, end=230, fill=(255, 255, 255, 255), width=18)
            draw.line([(128, 56), (128, 120)], fill=(255, 255, 255, 255), width=18)
        img.save(path, "PNG")

ensure_icon(os.path.join(icon_dir, "jellyfin.png"), (107, 79, 187, 255), "jellyfin")
ensure_icon(os.path.join(icon_dir, "youtube.png"), (230, 33, 23, 255), "youtube")
ensure_icon(os.path.join(icon_dir, "reboot.png"), (52, 120, 198, 255), "reboot")
ensure_icon(os.path.join(icon_dir, "power.png"), (180, 50, 50, 255), "power")
PYEOF

FONT_PATH="$FLEX_CFG_DIR/assets/fonts/OpenSans-Regular.ttf"
[[ -f "$FONT_PATH" ]] || FONT_PATH="/usr/share/flex-launcher/assets/fonts/OpenSans-Regular.ttf"

cat > "$FLEX_CFG_DIR/config.ini" << EOF
[General]
DefaultMenu=Main
VSync=true
OnLaunch=Blank
WrapEntries=true
ResetOnBack=true
MouseSelect=false
InhibitOSScreensaver=true

[Background]
Mode=Color
Color=#101218
Overlay=false

[Layout]
MaxButtons=4
IconSize=256
IconSpacing=5%
VCenter=50%

[Titles]
Enabled=true
Font=${FONT_PATH}
FontSize=36
Color=#F2F4F8
Opacity=100%
Shadows=false
OversizeMode=Shrink
Padding=20

[Highlight]
Enabled=true
FillColor=#FFFFFF
FillOpacity=20%
OutlineSize=0
CornerRadius=20
VPadding=30
HPadding=30

[Scroll Indicators]
Enabled=true
FillColor=#FFFFFF
OutlineSize=0
Opacity=100%

[Clock]
Enabled=false

[Screensaver]
Enabled=false

[Main]
Entry1=Jellyfin;${ICON_DIR}/jellyfin.png;/usr/local/bin/launch-jellyfin
Entry2=YouTube;${ICON_DIR}/youtube.png;/usr/local/bin/launch-youtube
EOF

if [[ "${ADD_POWER,,}" == "y" ]]; then
    cat >> "$FLEX_CFG_DIR/config.ini" << EOF
Entry3=Reboot;${ICON_DIR}/reboot.png;sudo systemctl reboot
Entry4=Power Off;${ICON_DIR}/power.png;sudo systemctl poweroff
EOF
    cat > /etc/sudoers.d/tv-power << EOF
${TARGET_USER} ALL=(ALL) NOPASSWD: /bin/systemctl reboot, /bin/systemctl poweroff
EOF
    chmod 440 /etc/sudoers.d/tv-power
fi

# --- 9. Configure Openbox & X11 1080p DPI ---
mkdir -p "$TARGET_HOME/.config/openbox"
cat > "$TARGET_HOME/.config/openbox/rc.xml" << 'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<openbox_config xmlns="http://openbox.org/3.4/rc">
  <desktops>
    <number>1</number>
  </desktops>
  <keyboard>
    <keybind key="A-F4">
      <action name="Close"/>
    </keybind>
  </keyboard>
  <applications>
    <application class="*">
      <decor>no</decor>
      <focus>yes</focus>
    </application>
  </applications>
</openbox_config>
EOF

echo "Xft.dpi: 96" > "$TARGET_HOME/.Xresources"

# --- 10. Configure HDMI-CEC Remote Control Bridge ---
cat > /usr/local/bin/cec-x11-bridge.py << 'PYEOF'
#!/usr/bin/env python3
import os
import re
import subprocess
import time

KEYMAP = {
    "00": "Return",          # Select / OK
    "01": "Up",              # Up
    "02": "Down",            # Down
    "03": "Left",            # Left
    "04": "Right",           # Right
    "09": "HOME_MENU",       # Root Menu -> Close active app back to Flex Launcher
    "0a": "HOME_MENU",       # Setup Menu
    "0b": "HOME_MENU",       # Contents Menu
    "0d": "Escape",          # Exit / Back (long press -> Close active app)
    "30": "Prior",           # Channel Up -> Page Up
    "31": "Next",            # Channel Down -> Page Down
    "44": "space",           # Play
    "45": "Escape",          # Stop
    "46": "space",           # Pause
    "48": "Left",            # Rewind
    "49": "Right",           # Fast Forward
    "4b": "Next",            # Forward / Next
    "4c": "Prior",           # Backward / Prev
}

PRESS_RE = re.compile(r">>\s*[0-9a-fA-F]{2}:44:([0-9a-fA-F]{2})")
RELEASE_RE = re.compile(r">>\s*[0-9a-fA-F]{2}:45")

def get_active_window_name():
    try:
        return subprocess.check_output(
            ["xdotool", "getactivewindow", "getwindowname"],
            stderr=subprocess.DEVNULL, text=True
        ).strip().lower()
    except Exception:
        return ""

def send_key(code):
    if code not in KEYMAP:
        return
    key = KEYMAP[code]
    if key == "HOME_MENU":
        if "flex" not in get_active_window_name():
            subprocess.run(["xdotool", "key", "Alt+F4"], check=False)
    else:
        subprocess.run(["xdotool", "key", "--clearmodifiers", key], check=False)

def main():
    os.environ.setdefault("DISPLAY", ":0")
    last_key = None
    press_time = 0.0

    while True:
        proc = subprocess.Popen(
            ["cec-client", "-t", "p", "-d", "8"],
            stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
            text=True,
            bufsize=1,
        )
        assert proc.stdout is not None
        for line in proc.stdout:
            m_press = PRESS_RE.search(line)
            if m_press:
                code = m_press.group(1).lower()
                if code != last_key:
                    last_key = code
                    press_time = time.monotonic()
                    send_key(code)
                continue

            if RELEASE_RE.search(line):
                if last_key == "0d" and (time.monotonic() - press_time) >= 1.2:
                    send_key("09")
                last_key = None
                press_time = 0.0

        proc.wait()
        time.sleep(2)

if __name__ == "__main__":
    main()
PYEOF
chmod +x /usr/local/bin/cec-x11-bridge.py

# --- 11. Configure .xinitrc (1080p Output + PipeWire Audio + Picom Unredirect) ---
cat > "$TARGET_HOME/.xinitrc" << 'EOF'
#!/usr/bin/env bash
xset -dpms
xset s off
xset s noblank

export XDG_RUNTIME_DIR="/run/user/$(id -u)"
if [[ -z "${DBUS_SESSION_BUS_ADDRESS:-}" ]]; then
    eval "$(dbus-launch --sh-syntax)"
fi

pipewire &
sleep 0.5
wireplumber &
sleep 0.5
pipewire-pulse &
sleep 0.5
pactl set-sink-mute @DEFAULT_SINK@ 0 2>/dev/null || true
pactl set-sink-volume @DEFAULT_SINK@ 100% 2>/dev/null || true

HDMI_OUT=$(xrandr | awk '/ connected/{print $1; exit}')
if [[ -n "$HDMI_OUT" ]]; then
    xrandr --output "$HDMI_OUT" --mode 1920x1080
fi

[[ -f ~/.Xresources ]] && xrdb -merge ~/.Xresources

openbox-session &
sleep 1

picom --backend xrender --unredir-if-possible --no-fading-openclose -b
unclutter -idle 1 -root &
/usr/local/bin/cec-x11-bridge.py &

while true; do
    flex-launcher -d
    sleep 1
done
EOF
chmod +x "$TARGET_HOME/.xinitrc"

rm -f /usr/local/bin/tv-diagnose
cat > /usr/local/bin/tv-diagnose << EOF
#!/usr/bin/env bash
exec bash "${SCRIPT_PATH}" --diagnose "\$@"
EOF
chmod +x /usr/local/bin/tv-diagnose

if [[ "${ENABLE_AUTOSTART,,}" == "y" ]]; then
    mkdir -p /etc/systemd/system/getty@tty1.service.d
    rm -f /etc/systemd/system/getty@tty1.service.d/dietpi-autologin.conf
    AUTOLOGIN_FILE="/etc/systemd/system/getty@tty1.service.d/zz-tv-autologin.conf"
    if [[ ! -f "$AUTOLOGIN_FILE" ]] || ! grep -q -- "--autologin ${TARGET_USER}" "$AUTOLOGIN_FILE"; then
        cat > "$AUTOLOGIN_FILE" << EOF
[Service]
ExecStart=
ExecStart=-/sbin/agetty --autologin ${TARGET_USER} --noclear %I \$TERM
EOF
        systemctl disable dietpi-autostart_custom.service 2>/dev/null || true
        systemctl daemon-reload
    else
        skip "TTY1 autologin already configured for $TARGET_USER."
    fi

    PROFILE_FILE="$TARGET_HOME/.bash_profile"
    touch "$PROFILE_FILE"
    if ! grep -q "exec startx" "$PROFILE_FILE"; then
        cat >> "$PROFILE_FILE" << 'EOF'

# Auto-start X11 + Flex Launcher on local TV console (TTY1)
if [[ -z "${DISPLAY:-}" && "$(tty)" == "/dev/tty1" ]]; then
    exec startx
fi
EOF
    fi
fi

chown -R "$TARGET_USER:$TARGET_USER" "$TARGET_HOME"

if [[ "$REBOOT_NEEDED" == "true" ]]; then
    ok "Setup complete! Run 'sudo reboot' now so the kernel and logind session changes take effect."
else
    ok "Setup complete! Run 'sudo systemctl restart getty@tty1' (or 'sudo reboot') to reload the TV session."
fi