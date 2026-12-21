#!/usr/bin/env bash
set -Eeuo pipefail

SCRIPT_PATH="$(realpath "$0")"
PROJECT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
MODULE_DIR="$PROJECT_DIR/modules"
INSTALLER_VERSION="0.1.0-rc1"
GITHUB_REPOSITORY="${TV_SETUP_GITHUB_REPOSITORY:-JameDevOfficial/dietpi-tv}"
INSTALLER_HOME="/usr/local/lib/dietpi-tv-setup"
VERSION_DIR="/usr/local/share/dietpi-tv-setup"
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

resolve_github_repository() {
    local repository="${GITHUB_REPOSITORY:-}"
    if [[ -z "$repository" && -r "$VERSION_DIR/repository" ]]; then
        repository=$(<"$VERSION_DIR/repository")
    fi
    if [[ -z "$repository" && -d "$PROJECT_DIR/.git" ]] && command -v git >/dev/null 2>&1; then
        local remote
        remote=$(git -C "$PROJECT_DIR" remote get-url origin 2>/dev/null || true)
        remote="${remote%.git}"
        if [[ "$remote" =~ github\.com[:/]([^/]+/[^/]+)$ ]]; then
            repository="${BASH_REMATCH[1]}"
        fi
    fi
    repository="${repository%.git}"
    if [[ ! "$repository" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]]; then
        err "GitHub repository is not configured. Set TV_SETUP_GITHUB_REPOSITORY=OWNER/REPO."
        return 1
    fi
    printf '%s\n' "$repository"
}

fetch_latest_release() {
    local repository="$1"
    local include_prerelease="${2:-false}"
    local release_json release_metadata release_endpoint
    if ! command -v curl >/dev/null 2>&1 || ! command -v python3 >/dev/null 2>&1; then
        err "Update checks require curl and python3."
        return 1
    fi
    if [[ "$include_prerelease" == "true" ]]; then
        release_endpoint="https://api.github.com/repos/${repository}/releases?per_page=100"
    else
        release_endpoint="https://api.github.com/repos/${repository}/releases/latest"
    fi
    if ! release_json=$(curl -fsSL "$release_endpoint"); then
        err "Could not query GitHub releases for ${repository}."
        return 1
    fi
    if ! release_metadata=$(python3 -c 'import json,sys; data=json.load(sys.stdin); releases=data if isinstance(data,list) else [data]; include_prerelease=sys.argv[1]=="true"; r=next((x for x in releases if not x.get("draft") and (not include_prerelease or x.get("prerelease"))),None); assets={x.get("name"):x for x in (r or {}).get("assets",[])}; a=assets.get("install.sh"); c=assets.get("install.sh.sha256"); print((r or {}).get("tag_name", "")); print(a.get("browser_download_url", "") if a else ""); print(c.get("browser_download_url", "") if c else ""); print(str(bool((r or {}).get("prerelease",False))).lower())' "$include_prerelease" <<< "$release_json"); then
        err "GitHub returned invalid release metadata."
        return 1
    fi
    LATEST_TAG="${release_metadata%%$'\n'*}"
    release_metadata="${release_metadata#*$'\n'}"
    LATEST_INSTALLER_URL="${release_metadata%%$'\n'*}"
    release_metadata="${release_metadata#*$'\n'}"
    LATEST_CHECKSUM_URL="${release_metadata%%$'\n'*}"
    LATEST_IS_PRERELEASE="${release_metadata#*$'\n'}"
    LATEST_VERSION="${LATEST_TAG#v}"
    if [[ -z "$LATEST_VERSION" || "$LATEST_INSTALLER_URL" != https://github.com/*/releases/download/*/install.sh || "$LATEST_CHECKSUM_URL" != https://github.com/*/releases/download/*/install.sh.sha256 ]]; then
        err "No matching GitHub release with the expected installer assets was found."
        return 1
    fi
}

check_for_update() {
    local repository="$1"
    fetch_latest_release "$repository" "$USE_PRERELEASE" || return 1
    local installed_version="unknown"
    if [[ -r "$VERSION_DIR/VERSION" ]]; then
        installed_version=$(<"$VERSION_DIR/VERSION")
    fi
    if [[ "$installed_version" == "$LATEST_VERSION" ]]; then
        printf 'DietPi TV setup is up to date (%s).\n' "$installed_version"
    elif [[ "$installed_version" == "unknown" ]]; then
        printf 'Latest release: %s (this installation has no recorded version; run --update to upgrade it).\n' "$LATEST_VERSION"
    elif [[ "$LATEST_IS_PRERELEASE" == "true" ]]; then
        printf 'Pre-release available: %s (installed: %s).\n' "$LATEST_VERSION" "$installed_version"
    else
        printf 'Update available: %s (installed: %s).\n' "$LATEST_VERSION" "$installed_version"
    fi
}

update_installer() {
    local repository="$1"
    shift
    local temporary_directory temporary_installer checksum_file expected_checksum actual_checksum installed_version="unknown"
    fetch_latest_release "$repository" "$USE_PRERELEASE" || return 1
    if [[ -r "$VERSION_DIR/VERSION" ]]; then
        installed_version=$(<"$VERSION_DIR/VERSION")
    fi
    if [[ "$installed_version" == "$LATEST_VERSION" ]]; then
        printf 'DietPi TV setup is already at the latest release (%s).\n' "$installed_version"
        return 0
    fi
    if [[ $EUID -ne 0 ]]; then
        err "Please run updates as root: sudo $0 --update"
        return 1
    fi
    mkdir -p "$INSTALLER_HOME"
    temporary_directory=$(mktemp -d "$INSTALLER_HOME/.update.XXXXXX")
    temporary_installer="$temporary_directory/install.sh"
    checksum_file="$temporary_directory/install.sh.sha256"
    if ! curl -fL --retry 3 "$LATEST_INSTALLER_URL" -o "$temporary_installer" \
       || ! curl -fL --retry 3 "$LATEST_CHECKSUM_URL" -o "$checksum_file"; then
        rm -rf "$temporary_directory"
        err "Could not download release ${LATEST_TAG}."
        return 1
    fi
    expected_checksum=$(awk 'NR == 1 { print $1 }' "$checksum_file")
    actual_checksum=$(sha256sum "$temporary_installer" | awk '{ print $1 }')
    if [[ ! "$expected_checksum" =~ ^[[:xdigit:]]{64}$ || "$expected_checksum" != "$actual_checksum" ]]; then
        rm -rf "$temporary_directory"
        err "Checksum verification failed for release ${LATEST_TAG}."
        return 1
    fi
    chmod 755 "$temporary_installer"
    local forwarded_args=() arg status
    for arg in "$@"; do
        [[ "$arg" == "--update" || "$arg" == "--pre-release" ]] || forwarded_args+=("$arg")
    done
    if [[ "$LATEST_IS_PRERELEASE" == "true" ]]; then
        printf 'Starting DietPi TV setup pre-release %s...\n' "$LATEST_VERSION"
    else
        printf 'Starting DietPi TV setup %s...\n' "$LATEST_VERSION"
    fi
    if bash "$temporary_installer" "${forwarded_args[@]}"; then
        status=0
    else
        status=$?
    fi
    rm -rf "$temporary_directory"
    return "$status"
}

generate_diagnostic_report() {
    local target_user="${TARGET_USER:-dietpi}"
    local target_home
    local target_uid
    target_home=$(getent passwd "$target_user" | cut -d: -f6)
    [[ -n "$target_home" ]] || target_home="/home/$target_user"
    target_uid=$(id -u "$target_user" 2>/dev/null || echo "1000")

    {
        echo "==================== DIETPI TV DIAGNOSTIC REPORT ===================="
        echo "Timestamp: $(date -Iseconds)"
        echo "--- SYSTEM & AUDIO ---"
        uname -a || true
        cat /boot/dietpi/.version 2>/dev/null || cat /etc/os-release || true
        ls -la /dev/dri /dev/snd /dev/hidraw* "/run/user/${target_uid}" 2>&1 || true
        aplay -l 2>&1 || true
        sudo -u "$target_user" XDG_RUNTIME_DIR="/run/user/${target_uid}" pactl info 2>&1 | grep -E 'Server Name|Default Sink' || true
        grep -E 'vc4|kms|audio|wifi' /boot/firmware/config.txt /boot/config.txt 2>/dev/null || true

        echo -e "\n--- NANOLEAF USB & DAEMON ---"
        lsusb | grep -i 37fa || true
        cat "$target_home/.config/nanoleaf/config.json" 2>/dev/null || true

        echo -e "\n--- NETWORK & WIFI ---"
        ip -br addr 2>&1 || true
        /usr/sbin/iw dev 2>&1 || true
        /usr/sbin/rfkill list 2>&1 || true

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
        dpkg -l | grep -E 'flex-launcher|vacuumtube|chromium|flatpak|openbox|picom|wmctrl|pipewire|libpam-systemd|cec-utils|xdotool|python3-tk|python3-hid|python3-pip|wpasupplicant|dhcpcd' || true
        flatpak list 2>&1 || true
        flatpak override --system --show nl.jknaapen.fladder 2>&1 || true
        cat "$target_home/.var/app/nl.jknaapen.fladder/config/mpv/mpv.conf" 2>/dev/null || true
        pgrep -af 'Xorg|openbox|picom|pipewire|wireplumber|flex-launcher|cec-x11-bridge|nanoleaf-daemon|VacuumTube|fladder|chromium' || true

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

UPDATE_REQUESTED=false
CHECK_UPDATE=false
USE_PRERELEASE=false
for arg in "$@"; do
    case "$arg" in
        --diagnose)
            generate_diagnostic_report
            exit 0
            ;;
        --non-interactive)
            NON_INTERACTIVE=true
            ;;
        --version)
            printf '%s\n' "$INSTALLER_VERSION"
            exit 0
            ;;
        --check-update)
            CHECK_UPDATE=true
            ;;
        --update)
            UPDATE_REQUESTED=true
            ;;
        --pre-release)
            USE_PRERELEASE=true
            ;;
    esac
done

if [[ "$CHECK_UPDATE" == "true" || "$UPDATE_REQUESTED" == "true" ]]; then
    if ! REPOSITORY=$(resolve_github_repository); then
        exit 1
    fi
    if [[ "$CHECK_UPDATE" == "true" ]]; then
        check_for_update "$REPOSITORY"
        exit $?
    fi
    update_installer "$REPOSITORY" "$@"
    exit $?
fi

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
    DEFAULT_USER=$(awk -F: '$3 >= 1000 && $3 < 60000 {print $1; exit}' /etc/passwd)
fi
if [[ -z "$DEFAULT_USER" ]]; then
    err "No suitable TV user was found. Create a non-root user before running setup."
    exit 1
fi

if [[ "$NON_INTERACTIVE" == "false" ]]; then
    echo -e "${GREEN}=== DietPi TV Client Setup (1080p X11 + Flex Launcher + Jellyfin + YouTube + Nanoleaf + CEC) ===${NC}"
    read -rp "Linux user for the TV session [$DEFAULT_USER]: " INPUT_USER
    TARGET_USER="${INPUT_USER:-$DEFAULT_USER}"

    read -rp "Jellyfin Server URL (used only if Flatpak fallback runs) [http://localhost:8096]: " JELLYFIN_URL
    JELLYFIN_URL="${JELLYFIN_URL:-http://localhost:8096}"

    read -rp "Enable automatic boot straight into Flex Launcher on TTY1? (y/n) [y]: " ENABLE_AUTOSTART
    ENABLE_AUTOSTART="${ENABLE_AUTOSTART:-y}"
else
    TARGET_USER="$DEFAULT_USER"
    JELLYFIN_URL="http://localhost:8096"
    ENABLE_AUTOSTART="y"
fi

if [[ -z "$TARGET_USER" || "$TARGET_USER" == -* || "$TARGET_USER" == *[!a-zA-Z0-9_.-]* ]]; then
    err "Invalid Linux username: $TARGET_USER"
    exit 1
fi
if ! id "$TARGET_USER" &>/dev/null; then
    log "Creating user $TARGET_USER..."
    useradd -m -s /bin/bash -- "$TARGET_USER"
fi
TARGET_HOME=$(getent passwd "$TARGET_USER" | cut -d: -f6)
if [[ -z "$TARGET_HOME" || ! -d "$TARGET_HOME" ]]; then
    err "Could not resolve a home directory for $TARGET_USER."
    exit 1
fi
TARGET_UID=$(id -u "$TARGET_USER")
rm -f "$TARGET_HOME/.config/flex-launcher/assets/icons/limusic.png"
# --- 2. Enable Raspberry Pi KMS GPU, HDMI Audio & Onboard Wi-Fi ---
CONFIG_TXT="/boot/firmware/config.txt"
[[ -f "$CONFIG_TXT" ]] || CONFIG_TXT="/boot/config.txt"
REBOOT_NEEDED=false

if [[ -f "$CONFIG_TXT" ]]; then
    if grep -Eq '^[[:space:]]*dtoverlay=vc4-kms-v3d$' "$CONFIG_TXT" \
       && ! grep -Eq '^[[:space:]]*dtparam=audio=off' "$CONFIG_TXT" \
       && ! grep -Eq 'vc4-kms-v3d,noaudio' "$CONFIG_TXT" \
       && ! grep -Eq '^[[:space:]]*dtoverlay=disable-wifi' "$CONFIG_TXT"; then
        skip "Boot GPU overlay, HDMI audio, and Wi-Fi hardware already enabled in $CONFIG_TXT."
    else
        log "Enabling vc4-kms-v3d, HDMI audio, and Wi-Fi hardware in $CONFIG_TXT..."
        cp -n "$CONFIG_TXT" "${CONFIG_TXT}.bak" 2>/dev/null || true
        sed -i 's/^[[:space:]]*dtoverlay=vc4-fkms-v3d/#dtoverlay=vc4-fkms-v3d/' "$CONFIG_TXT"
        sed -i 's/^[[:space:]]*dtparam=audio=off/#dtparam=audio=off/' "$CONFIG_TXT"
        sed -i 's/^[[:space:]]*dtoverlay=disable-wifi/#dtoverlay=disable-wifi/' "$CONFIG_TXT"
        sed -i 's/dtoverlay=vc4-kms-v3d,noaudio/dtoverlay=vc4-kms-v3d/g' "$CONFIG_TXT"
        sed -i 's/^[[:space:]]*#[[:space:]]*dtoverlay=vc4-kms-v3d/dtoverlay=vc4-kms-v3d/' "$CONFIG_TXT"
        grep -Eq '^[[:space:]]*dtoverlay=vc4-kms-v3d' "$CONFIG_TXT" || echo "dtoverlay=vc4-kms-v3d" >> "$CONFIG_TXT"
        REBOOT_NEEDED=true
        ok "GPU, HDMI audio, and Wi-Fi overlay enabled in $CONFIG_TXT."
    fi
fi

# Remove legacy Broadcom ALSA overrides that break vc4-hdmi IEC958 audio routing
if [[ -f /etc/asound.conf || -f "$TARGET_HOME/.asoundrc" ]]; then
    rm -f /etc/asound.conf "$TARGET_HOME/.asoundrc"
    ok "Removed legacy ALSA config overrides so vc4-hdmi handles audio natively."
fi
# --- 3. Install Base Packages, PipeWire, Wi-Fi, Nanoleaf HID & GUI Toolkits ---
REQUIRED_PKGS=(
    xorg xinit x11-xserver-utils xserver-xorg-legacy
    openbox obconf picom wmctrl unclutter dbus-x11
    libpam-systemd pipewire pipewire-pulse wireplumber pulseaudio-utils alsa-utils
    libgl1-mesa-dri mesa-va-drivers mesa-vulkan-drivers libgles2 libegl1
    libsdl2-2.0-0 libsdl2-image-2.0-0 libsdl2-ttf-2.0-0
    curl wget ca-certificates jq gnupg usbutils
    python3 python3-pil python3-pil.imagetk python3-tk python3-numpy python3-pip python3-hid libhidapi-hidraw0
    wpasupplicant dhcpcd-base iw rfkill wireless-tools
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
    skip "All base X11, Openbox, Picom, PipeWire audio, Wi-Fi, Nanoleaf HID, and CEC packages are already installed."
else
    log "Installing missing packages: ${MISSING_PKGS[*]}..."
    export DEBIAN_FRONTEND=noninteractive
    apt-get update 2>&1 | tee -a "$LOG_FILE"
    apt-get install -y --no-install-recommends "${MISSING_PKGS[@]}" 2>&1 | tee -a "$LOG_FILE"
    REBOOT_NEEDED=true
    ok "Base, session, Wi-Fi, Nanoleaf HID, and audio packages installed."
fi

groupadd -f plugdev
python3 -c "import mss" 2>/dev/null || pip3 install --break-system-packages --no-cache-dir mss 2>&1 | tee -a "$LOG_FILE"
usermod -aG video,render,input,tty,audio,netdev,plugdev "$TARGET_USER" 2>/dev/null || true
/usr/sbin/rfkill unblock wifi 2>/dev/null || true

# Configure udev rules for non-root Nanoleaf USB HID access (VID 37FA : PID 8202)
UDEV_NANOLEAF="/etc/udev/rules.d/99-nanoleaf-usb.rules"
cat > "$UDEV_NANOLEAF" << 'EOF'
SUBSYSTEM=="hidraw", ATTRS{idVendor}=="37fa", ATTRS{idProduct}=="8202", MODE="0666", GROUP="plugdev", TAG+="uaccess"
SUBSYSTEM=="usb", ATTR{idVendor}=="37fa", ATTR{idProduct}=="8202", MODE="0666", GROUP="plugdev", TAG+="uaccess"
EOF
udevadm control --reload-rules 2>/dev/null || true
udevadm trigger --attr-match=idVendor=37fa 2>/dev/null || true

# Ensure /run/user/<uid> exists on boot for XDG_RUNTIME_DIR, PipeWire & Nanoleaf IPC sockets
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
    flatpak override --system --device=all --socket=pulseaudio --filesystem=xdg-run/pipewire-0 nl.jknaapen.fladder 2>/dev/null || warn "Could not configure Fladder Flatpak permissions."

    MPV_CONF_DIR="$TARGET_HOME/.var/app/nl.jknaapen.fladder/config/mpv"
    mkdir -p "$MPV_CONF_DIR"
    cat > "$MPV_CONF_DIR/mpv.conf" << 'EOF'
profile=fast
scale=spline36
cscale=bilinear
dscale=mitchell
deinterlace=auto
EOF
    ok "Fladder Flatpak audio, device access, and mpv scaling configured."
fi
# Shared components used by the fullscreen Tk screens.
mkdir -p /usr/local/lib
cat > /usr/local/lib/tv_ui.py << 'PYEOF'
#!/usr/bin/env python3
import math
import tkinter as tk

AMBER = "#F59E0B"
AMBER_SOFT = "#FBBF24"
BG_CANVAS = "#0B0B0D"
BG_CARD = "#18181D"
BG_ELEVATED = "#24242B"
BG_FOCUS = "#30240F"
BORDER_SUB = "#34343E"
CORAL = "#F87171"
IVORY = "#F4F1EA"
MINT = "#34D399"
STONE = "#A8A298"


def draw_rounded_rect(canvas, x1, y1, x2, y2, r=10, fill="", outline="", width=1, tags=()):
    """Draw a rounded polygon on a Tk Canvas and return its item id."""
    r = max(0.0, min(float(r), (x2 - x1) / 2, (y2 - y1) / 2))
    if r == 0:
        return canvas.create_rectangle(x1, y1, x2, y2, fill=fill, outline=outline, width=width, tags=tags)

    corners = (
        (x1 + r, y1 + r, 180, 270),
        (x2 - r, y1 + r, 270, 360),
        (x2 - r, y2 - r, 0, 90),
        (x1 + r, y2 - r, 90, 180),
    )
    points = []
    for cx, cy, begin, finish in corners:
        for step in range(9):
            angle = math.radians(begin + (finish - begin) * step / 8)
            points.extend((cx + r * math.cos(angle), cy + r * math.sin(angle)))
    return canvas.create_polygon(
        *points, fill=fill, outline=outline, width=width,
        smooth=True, splinesteps=12, tags=tags,
    )


class RoundedCard(tk.Canvas):
    """Canvas-backed container with rounded corners."""
    def __init__(self, parent, radius=22, bg_color=BG_CARD, border_color=BORDER_SUB,
                 border_width=1.5, pad_x=24, pad_y=18, parent_bg=BG_CANVAS, **kwargs):
        super().__init__(parent, bg=parent_bg, highlightthickness=0, bd=0, **kwargs)
        self.radius = radius
        self.bg_color = bg_color
        self.border_color = border_color
        self.border_width = border_width
        self.pad_x = pad_x
        self.pad_y = pad_y
        self.inner = tk.Frame(self, bg=bg_color)
        self._win_id = self.create_window(pad_x, pad_y, window=self.inner, anchor="nw")
        self.bind("<Configure>", self._on_resize)
        self.inner.bind("<Configure>", self._on_inner_resize)

    def set_style(self, bg_color=None, border_color=None, border_width=None):
        if bg_color is not None:
            self.bg_color = bg_color
            self.inner.configure(bg=bg_color)
        if border_color is not None:
            self.border_color = border_color
        if border_width is not None:
            self.border_width = border_width
        self._redraw()

    def _on_inner_resize(self, _event=None):
        req_h = self.inner.winfo_reqheight() + self.pad_y * 2
        if self.winfo_height() != req_h and req_h > self.pad_y * 2:
            self.configure(height=req_h)

    def _on_resize(self, event):
        self.itemconfigure(self._win_id, width=max(10, event.width - self.pad_x * 2))
        self._redraw()

    def _redraw(self):
        self.delete("card_bg")
        width = self.winfo_width()
        height = self.winfo_height()
        if width < 6 or height < 6:
            return
        inset = max(1.0, self.border_width)
        draw_rounded_rect(
            self, inset, inset, width - inset, height - inset,
            r=self.radius, fill=self.bg_color, outline=self.border_color,
            width=self.border_width, tags=("card_bg",),
        )
        self.tag_lower("card_bg")


class PillBadge(tk.Canvas):
    """Compact rounded status badge."""
    def __init__(self, parent, text="", fg=IVORY, bg=BG_ELEVATED, border=BORDER_SUB,
                 parent_bg=BG_CANVAS, font=("DejaVu Sans", 14, "bold"), pad_x=18, pad_y=8):
        super().__init__(parent, bg=parent_bg, highlightthickness=0, bd=0, height=40)
        self.fg = fg
        self.bg_fill = bg
        self.border = border
        self.font = font
        self.pad_x = pad_x
        self.pad_y = pad_y
        self.text_str = text
        self.bind("<Configure>", lambda _event: self._redraw())
        self.set_badge(text, fg, bg, border)

    def set_badge(self, text, fg=None, bg=None, border=None):
        self.text_str = text
        if fg is not None:
            self.fg = fg
        if bg is not None:
            self.bg_fill = bg
        if border is not None:
            self.border = border
        self.configure(width=max(110, len(text) * 11 + self.pad_x * 2), height=42)
        self._redraw()

    def _redraw(self):
        self.delete("all")
        width = self.winfo_width()
        height = self.winfo_height()
        if width < 10 or height < 10:
            return
        draw_rounded_rect(
            self, 2, 2, width - 2, height - 2, r=(height - 4) / 2,
            fill=self.bg_fill, outline=self.border, width=1.5,
        )
        self.create_text(width / 2, height / 2, text=self.text_str, fill=self.fg, font=self.font)


class RoundedMeter(tk.Canvas):
    """Rounded progress or slider bar."""
    def __init__(self, parent, value=0.5, fill_color=AMBER, track_color=BG_ELEVATED,
                 parent_bg=BG_CARD, height=16):
        super().__init__(parent, bg=parent_bg, highlightthickness=0, bd=0, height=height)
        self.value = max(0.0, min(1.0, float(value)))
        self.fill_color = fill_color
        self.track_color = track_color
        self.bind("<Configure>", lambda _event: self._redraw())

    def set_value(self, value, fill_color=None):
        self.value = max(0.0, min(1.0, float(value)))
        if fill_color is not None:
            self.fill_color = fill_color
        self._redraw()

    def _redraw(self):
        self.delete("all")
        width = self.winfo_width()
        height = self.winfo_height()
        if width < 8 or height < 6:
            return
        radius = height / 2
        draw_rounded_rect(self, 0, 0, width, height, r=radius, fill=self.track_color, outline="")
        fill_width = max(height, int(width * self.value)) if self.value > 0.01 else 0
        if fill_width:
            draw_rounded_rect(
                self, 0, 0, min(width, fill_width), height,
                r=radius, fill=self.fill_color, outline="",
            )


if __name__ == "__main__":
    raise SystemExit("tv_ui is a shared module and is not an application")
PYEOF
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

    def _ensure_mss(self):
        if self.sct is None:
            os.environ.setdefault("DISPLAY", ":0")
            self.sct = mss.mss()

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
# --- 10. Create Fullscreen & 1080p-Scaled App Launch Wrappers ---
log "Updating application launch wrappers..."

cat > /usr/local/bin/launch-jellyfin << EOF
#!/usr/bin/env bash
export DISPLAY="\${DISPLAY:-:0}"
export XDG_RUNTIME_DIR="/run/user/\$(id -u)"
export GDK_SCALE=1

if flatpak info nl.jknaapen.fladder >/dev/null 2>&1; then
    export NO_AT_BRIDGE=1
    export GTK_THEME=Adwaita:dark
    (
        sleep 1.2
        SENT_F11=0
        while pgrep -f "nl.jknaapen.fladder" >/dev/null 2>&1; do
            WID=\$(wmctrl -lx | awk 'tolower(\$0) ~ /fladder/ {print \$1; exit}')
            if [[ -n "\$WID" ]]; then
                xprop -id "\$WID" -remove _GTK_FRAME_EXTENTS 2>/dev/null || true
                STATE=\$(xprop -id "\$WID" _NET_WM_STATE 2>/dev/null || true)
                if [[ "\$STATE" != *"_NET_WM_STATE_FULLSCREEN"* ]]; then
                    wmctrl -i -a "\$WID" 2>/dev/null || true
                    if [[ "\$SENT_F11" -lt 2 ]]; then
                        xdotool key --window "\$WID" F11 2>/dev/null || true
                        SENT_F11=\$((SENT_F11 + 1))
                        sleep 0.4
                    fi
                    wmctrl -i -r "\$WID" -b add,fullscreen 2>/dev/null || true
                fi
            fi
            sleep 1
        done
    ) &
    exec flatpak run --env=NO_AT_BRIDGE=1 --env=GTK_THEME=Adwaita:dark --socket=pulseaudio --filesystem=xdg-run/pipewire-0 --device=all nl.jknaapen.fladder "\$@"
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
# --- 11. Configure Flex Launcher (Obsidian & Warm Amber Theme + Submenu) ---
log "Updating Flex Launcher theme, custom icons, and Options submenu..."
FLEX_CFG_DIR="$TARGET_HOME/.config/flex-launcher"
ICON_DIR="$FLEX_CFG_DIR/assets/icons"
mkdir -p "$FLEX_CFG_DIR" "$ICON_DIR" "$TARGET_HOME/.local/share/flex-launcher"

if [[ -d /usr/share/flex-launcher/assets && ! -d "$FLEX_CFG_DIR/assets/fonts" ]]; then
    cp -rn /usr/share/flex-launcher/assets/* "$FLEX_CFG_DIR/assets/" 2>/dev/null || true
fi

[[ -s "$ICON_DIR/jellyfin.png" ]] || curl -fsSL "https://raw.githubusercontent.com/jellyfin/jellyfin-ux/master/branding/SVG/icon-transparent.png" -o "$ICON_DIR/jellyfin.png" 2>/dev/null || true
[[ -s "$ICON_DIR/youtube.png" ]]  || curl -fsSL "https://upload.wikimedia.org/wikipedia/commons/thumb/0/09/YouTube_full-color_icon_%282017%29.svg/512px-YouTube_full-color_icon_%282017%29.svg.png" -o "$ICON_DIR/youtube.png" 2>/dev/null || true

# Regenerate cohesive Obsidian & Warm Amber pill icons for all Options tiles
rm -f "$ICON_DIR"/{options,nanoleaf,sysinfo,wifi,settings,reboot,power,back}.png
python3 - "$ICON_DIR" << 'PYEOF'
import math, os, sys
from PIL import Image, ImageDraw

icon_dir = sys.argv[1]

def make_tile(path, bg_fill, border_col, accent_col, shape):
    img = Image.new("RGBA", (256, 256), (0, 0, 0, 0))
    draw = ImageDraw.Draw(img)
    draw.rounded_rectangle([14, 14, 242, 242], radius=56, fill=bg_fill, outline=border_col, width=4)
    ivory = (244, 241, 234, 255)

    if shape == "jellyfin":
        draw.polygon([(128, 56), (68, 184), (188, 184)], fill=ivory)
        draw.polygon([(128, 96), (96, 164), (160, 164)], fill=bg_fill)
    elif shape == "youtube":
        draw.polygon([(104, 84), (104, 172), (176, 128)], fill=ivory)
    elif shape == "options":
        cx, cy = 128, 128
        for i in range(8):
            ang = math.radians(i * 45)
            draw.line([(cx + math.cos(ang)*42, cy + math.sin(ang)*42), (cx + math.cos(ang)*66, cy + math.sin(ang)*66)], fill=accent_col, width=16)
        draw.ellipse([84, 84, 172, 172], outline=ivory, width=16)
    elif shape == "nanoleaf":
        # Ambient light halo frame + glowing amber corners
        draw.rounded_rectangle([64, 78, 192, 178], radius=18, outline=ivory, width=12)
        for px, py in [(64, 78), (128, 62), (192, 78), (208, 128), (192, 178), (128, 194), (64, 178), (48, 128)]:
            draw.ellipse([px - 10, py - 10, px + 10, py + 10], fill=accent_col)
    elif shape == "sysinfo":
        draw.rounded_rectangle([66, 66, 190, 190], radius=34, outline=accent_col, width=12)
        draw.ellipse([119, 92, 137, 110], fill=ivory)
        draw.rounded_rectangle([120, 122, 136, 166], radius=6, fill=ivory)
    elif shape == "wifi":
        draw.arc([62, 78, 194, 210], start=225, end=315, fill=ivory, width=14)
        draw.arc([86, 104, 170, 188], start=225, end=315, fill=accent_col, width=14)
        draw.ellipse([117, 152, 139, 174], fill=ivory)
    elif shape == "settings":
        for y, kx in [(92, 104), (128, 156), (164, 116)]:
            draw.line([(72, y), (184, y)], fill=ivory, width=11)
            draw.ellipse([kx - 14, y - 14, kx + 14, y + 14], fill=accent_col)
    elif shape == "reboot":
        draw.arc([72, 72, 184, 184], start=30, end=330, fill=accent_col, width=16)
        draw.polygon([(176, 84), (194, 114), (158, 110)], fill=ivory)
    elif shape == "power":
        draw.arc([72, 72, 184, 184], start=310, end=230, fill=accent_col, width=16)
        draw.line([(128, 56), (128, 120)], fill=ivory, width=16)
    elif shape == "back":
        draw.line([(88, 128), (174, 128)], fill=ivory, width=16)
        draw.polygon([(74, 128), (118, 92), (118, 164)], fill=accent_col)

    img.save(path, "PNG")

# Keep Jellyfin & YouTube if downloaded cleanly; otherwise synthesize
for name, col, shp in [("jellyfin.png", (107, 79, 187, 255), "jellyfin"), ("youtube.png", (215, 38, 38, 255), "youtube")]:
    p = os.path.join(icon_dir, name)
    valid = False
    if os.path.exists(p) and os.path.getsize(p) > 500:
        try:
            with Image.open(p) as im:
                im.verify()
            valid = True
        except Exception:
            valid = False
    if not valid:
        make_tile(p, col, (255, 255, 255, 40), (255, 255, 255, 255), shp)

obsidian = (24, 24, 29, 255)
stroke   = (52, 52, 62, 255)
amber    = (245, 158, 11, 255)
mint     = (52, 211, 153, 255)
coral    = (248, 113, 113, 255)
stone    = (168, 162, 152, 255)

make_tile(os.path.join(icon_dir, "options.png"),  obsidian, stroke, amber, "options")
make_tile(os.path.join(icon_dir, "nanoleaf.png"), obsidian, stroke, amber, "nanoleaf")
make_tile(os.path.join(icon_dir, "sysinfo.png"),  obsidian, stroke, amber, "sysinfo")
make_tile(os.path.join(icon_dir, "wifi.png"),     obsidian, stroke, mint,  "wifi")
make_tile(os.path.join(icon_dir, "settings.png"), obsidian, stroke, amber, "settings")
make_tile(os.path.join(icon_dir, "reboot.png"),   obsidian, stroke, amber, "reboot")
make_tile(os.path.join(icon_dir, "power.png"),    obsidian, stroke, coral, "power")
make_tile(os.path.join(icon_dir, "back.png"),     obsidian, stroke, stone, "back")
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
Color=#0B0B0D
Overlay=false

[Layout]
MaxButtons=4
IconSize=256
IconSpacing=5%
VCenter=50%

[Titles]
Enabled=true
Font=${FONT_PATH}
FontSize=34
Color=#F4F1EA
Opacity=100%
Shadows=false
OversizeMode=Shrink
Padding=22

[Highlight]
Enabled=true
FillColor=#F59E0B
FillOpacity=20%
OutlineSize=2
OutlineColor=#F59E0B
CornerRadius=28
VPadding=30
HPadding=30

[Scroll Indicators]
Enabled=true
FillColor=#F59E0B
OutlineSize=0
Opacity=100%

[Clock]
Enabled=false

[Screensaver]
Enabled=false

[Main]
Entry1=Jellyfin;${ICON_DIR}/jellyfin.png;/usr/local/bin/launch-jellyfin
Entry2=YouTube;${ICON_DIR}/youtube.png;/usr/local/bin/launch-youtube
Entry3=Options;${ICON_DIR}/options.png;:submenu Options

[Options]
Entry1=Nanoleaf LEDs;${ICON_DIR}/nanoleaf.png;/usr/local/bin/tv-nanoleaf
Entry2=System Info;${ICON_DIR}/sysinfo.png;/usr/local/bin/tv-sysinfo
Entry3=Wi-Fi;${ICON_DIR}/wifi.png;/usr/local/bin/tv-wifi
Entry4=Audio & UI;${ICON_DIR}/settings.png;/usr/local/bin/tv-av-settings
Entry5=Reboot;${ICON_DIR}/reboot.png;sudo /usr/bin/systemctl reboot
Entry6=Power Off;${ICON_DIR}/power.png;sudo /usr/bin/systemctl poweroff
Entry7=Back;${ICON_DIR}/back.png;:back
EOF

cat > /etc/sudoers.d/tv-power << EOF
${TARGET_USER} ALL=(ALL) NOPASSWD: /usr/bin/systemctl reboot, /usr/bin/systemctl poweroff, /usr/bin/systemctl restart getty@tty1, /bin/systemctl reboot, /bin/systemctl poweroff, /bin/systemctl restart getty@tty1, /usr/local/sbin/tv-wifi-apply, /usr/sbin/iw, /usr/sbin/rfkill, /usr/sbin/ip
EOF
chmod 440 /etc/sudoers.d/tv-power
# --- 12. Configure Openbox & X11 1080p DPI ---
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

# --- 13. Configure HDMI-CEC Remote Control Bridge ---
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
# --- 14. Configure .xinitrc (1080p + PipeWire + Picom + Nanoleaf Daemon + CEC) ---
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
xsetroot -solid "#0B0B0D"

[[ -f ~/.Xresources ]] && xrdb -merge ~/.Xresources

openbox-session &
sleep 1

picom --backend xrender --unredir-if-possible --no-fading-openclose -b
unclutter -idle 1 -root &
/usr/local/bin/cec-x11-bridge.py &

# Start Nanoleaf USB screen-mirror daemon in background
(
    while true; do
        /usr/local/bin/nanoleaf-daemon
        sleep 2
    done
) &

while true; do
    flex-launcher -d
    sleep 1
done
EOF
chmod +x "$TARGET_HOME/.xinitrc"

rm -f /usr/local/bin/tv-diagnose
cat > /usr/local/bin/tv-diagnose << EOF
#!/usr/bin/env bash
exec bash "${INSTALLER_HOME}/install.sh" --diagnose "\$@"
EOF
chmod +x /usr/local/bin/tv-diagnose

mkdir -p "$INSTALLER_HOME" "$VERSION_DIR"
if [[ -f "$SCRIPT_PATH" && "$SCRIPT_PATH" != "$INSTALLER_HOME/install.sh" ]]; then
    install -m 755 "$SCRIPT_PATH" "$INSTALLER_HOME/install.sh"
fi
if [[ -d "$MODULE_DIR" ]]; then
    cp -a "$MODULE_DIR" "$INSTALLER_HOME/"
fi
if [[ -f "$PROJECT_DIR/VERSION" ]]; then
    install -m 644 "$PROJECT_DIR/VERSION" "$INSTALLER_HOME/VERSION"
fi
printf '%s\n' "$INSTALLER_VERSION" > "$VERSION_DIR/VERSION"
release_repository="${GITHUB_REPOSITORY:-${TV_SETUP_GITHUB_REPOSITORY:-}}"
if [[ -z "$release_repository" ]]; then
    release_repository=$(resolve_github_repository 2>/dev/null || true)
fi
if [[ "$release_repository" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]]; then
    printf '%s\n' "$release_repository" > "$VERSION_DIR/repository"
fi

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
    ok "Setup complete! Run 'sudo reboot' now so the new HID/X11 packages and udev rules take effect."
else
    ok "Setup complete! Run 'sudo systemctl restart getty@tty1' (or 'sudo reboot') to reload the TV session."
fi