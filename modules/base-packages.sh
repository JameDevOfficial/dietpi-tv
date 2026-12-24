# --- 3. Install Base Packages, PipeWire, Wi-Fi, Nanoleaf HID & GUI Toolkits ---
REQUIRED_PKGS=(
    xorg xinit x11-xserver-utils xserver-xorg-legacy
    openbox obconf picom wmctrl unclutter dbus-x11 kf6-breeze-icon-theme
    libpam-systemd pipewire pipewire-pulse wireplumber pulseaudio-utils alsa-utils
    libgl1-mesa-dri mesa-va-drivers mesa-vulkan-drivers libgles2 libegl1
    libsdl2-2.0-0 libsdl2-image-2.0-0 libsdl2-ttf-2.0-0
    curl wget ca-certificates jq gnupg usbutils
    python3 python3-dbus python3-pil python3-pil.imagetk python3-tk python3-numpy python3-pip python3-hid libhidapi-hidraw0
    wpasupplicant dhcpcd-base iw rfkill wireless-tools
    xdotool cec-utils
    flatpak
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
