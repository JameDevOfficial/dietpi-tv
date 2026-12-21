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

