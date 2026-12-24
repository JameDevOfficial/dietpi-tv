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

receiver_config="${XDG_CONFIG_HOME:-$HOME/.config}/wireplumber/wireplumber.conf.d/90-tv-receiver.conf"
bluetooth_receiver=false
if [[ -x /usr/bin/bluealsa-aplay ]] && systemctl is-enabled --quiet bluealsa.service; then
    if mkdir -p "$(dirname "$receiver_config")" &&
        printf '%s\n' 'wireplumber.profiles = { main = { monitor.bluez = disabled } }' > "$receiver_config"; then
        bluetooth_receiver=true
    fi
else
    rm -f -- "$receiver_config"
fi
pipewire &
sleep 0.5
wireplumber &
sleep 0.5
pipewire-pulse &
sleep 0.5
python3 /usr/local/lib/tv_audio.py &
if "$bluetooth_receiver"; then
    (
        exec 9>"$XDG_RUNTIME_DIR/tv-bluealsa-playback.lock" || exit 1
        flock -n 9 || exit 0
        playback_pid=
        trap 'if [[ -n "$playback_pid" ]]; then kill "$playback_pid" 2>/dev/null; wait "$playback_pid"; fi; exit 0' HUP TERM INT
        export PULSE_PROP="application.name='Bluetooth Audio'"
        while true; do
            if pactl info >/dev/null 2>&1 && systemctl is-active --quiet bluealsa.service; then
                /usr/bin/bluealsa-aplay -S -D pulse --single-audio --volume=software &
                playback_pid=$!
                wait "$playback_pid"
                playback_pid=
            fi
            sleep 4
        done
    ) &
fi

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

# Start Nanoleaf USB screen-mirror daemon in background
(
    while true; do
        /usr/local/bin/nanoleaf-daemon
        sleep 2
    done
) &

# Keep Quick Controls ready even when Bluetooth is unavailable. The overlay's
# per-display lock also covers the Green key's on-demand startup path.
stop_child() {
    if [[ -n "$1" ]]; then
        kill "$1" 2>/dev/null || true
        wait "$1" 2>/dev/null || true
    fi
}

overlay_supervisor=
launcher_pid=
airplay_supervisor=
cleanup_overlay() {
    stop_child "$airplay_supervisor"
    stop_child "$overlay_supervisor"
    /usr/local/bin/tv-overlay.py --stop
    stop_child "$launcher_pid"
}
trap cleanup_overlay EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM
session_pid=$$
/usr/local/bin/tv-airplay-session &
airplay_supervisor=$!
(
    overlay_child=
    trap 'stop_child "$overlay_child"; exit 0' HUP INT TERM
    while kill -0 "$session_pid" 2>/dev/null; do
        /usr/local/bin/tv-overlay.py --daemon &
        overlay_child=$!
        wait "$overlay_child"
        sleep 2 &
        overlay_child=$!
        wait "$overlay_child"
    done
) &
overlay_supervisor=$!

/usr/local/bin/cec-x11-bridge.py &

while true; do
    flex-launcher -d &
    launcher_pid=$!
    wait "$launcher_pid"
    launcher_pid=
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
