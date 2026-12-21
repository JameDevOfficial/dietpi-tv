# --- 10. Create Fullscreen & 1080p-Scaled App Launch Wrappers ---
log "Updating application launch wrappers..."

cat > /usr/local/bin/launch-jellyfin << 'EOF'
#!/usr/bin/env bash
export DISPLAY="${DISPLAY:-:0}"
export XDG_RUNTIME_DIR="/run/user/$(id -u)"
export QT_QPA_PLATFORM=xcb
APP_STATE="${XDG_RUNTIME_DIR}/tv-current-app"
APP_STATE_VALUE="jellyfin|$$"
printf '%s\n' "$APP_STATE_VALUE" > "$APP_STATE"
cleanup() {
    [[ -r "$APP_STATE" && "$(<"$APP_STATE")" == "$APP_STATE_VALUE" ]] && rm -f "$APP_STATE"
}
trap cleanup EXIT
flatpak run --system org.jellyfin.JellyfinDesktop --tv --fullscreen "$@"
EOF

cat > /usr/local/bin/launch-fladder << 'EOF'
#!/usr/bin/env bash
export DISPLAY="${DISPLAY:-:0}"
export XDG_RUNTIME_DIR="/run/user/$(id -u)"
APP_STATE="${XDG_RUNTIME_DIR}/tv-current-app"
APP_STATE_VALUE="fladder|$$"
printf '%s\n' "$APP_STATE_VALUE" > "$APP_STATE"
cleanup() {
    [[ -r "$APP_STATE" && "$(<"$APP_STATE")" == "$APP_STATE_VALUE" ]] && rm -f "$APP_STATE"
}
trap cleanup EXIT
(
    for _attempt in {1..60}; do
        window=$(xdotool search --onlyvisible --class nl.jknaapen.fladder 2>/dev/null | tail -n 1 || true)
        if [[ -n "$window" ]]; then
            wmctrl -ir "$window" -b add,fullscreen
            exit
        fi
        sleep 0.25
    done
) &
flatpak run --system nl.jknaapen.fladder "$@"
EOF

cat > /usr/local/bin/launch-kodi << 'EOF'
#!/usr/bin/env bash
export DISPLAY="${DISPLAY:-:0}"
export XDG_RUNTIME_DIR="/run/user/$(id -u)"
APP_STATE="${XDG_RUNTIME_DIR}/tv-current-app"
APP_STATE_VALUE="kodi|$$"
printf '%s\n' "$APP_STATE_VALUE" > "$APP_STATE"
cleanup() {
    [[ -r "$APP_STATE" && "$(<"$APP_STATE")" == "$APP_STATE_VALUE" ]] && rm -f "$APP_STATE"
}
trap cleanup EXIT
kodi --standalone --fullscreen "$@"
EOF

cat > /usr/local/bin/launch-jellyfin-vue << 'EOF'
#!/usr/bin/env bash
export DISPLAY="${DISPLAY:-:0}"
export XDG_RUNTIME_DIR="/run/user/$(id -u)"
APP_STATE="${XDG_RUNTIME_DIR}/tv-current-app"
APP_STATE_VALUE="vue|$$"
printf '%s\n' "$APP_STATE_VALUE" > "$APP_STATE"
cleanup() {
    [[ -r "$APP_STATE" && "$(<"$APP_STATE")" == "$APP_STATE_VALUE" ]] && rm -f "$APP_STATE"
}
trap cleanup EXIT
mkdir -p "${HOME}/.config/chromium-jellyfin-vue"
chromium --kiosk --start-fullscreen --force-device-scale-factor=1 \
    --user-data-dir="${HOME}/.config/chromium-jellyfin-vue" \
    --app="https://jf-vue.pages.dev" --ozone-platform=x11 "$@"
EOF

cat > /usr/local/bin/launch-jellium << 'EOF'
#!/usr/bin/env bash
export DISPLAY="${DISPLAY:-:0}"
export XDG_RUNTIME_DIR="/run/user/$(id -u)"
export TMPDIR="${TMPDIR:-/var/tmp}"
APP_STATE="${XDG_RUNTIME_DIR}/tv-current-app"
APP_STATE_VALUE="jellium|$$"
APPIMAGE="/opt/jellium/JelliumDesktop.AppImage"
if [[ ! -x "$APPIMAGE" ]]; then
    echo "Jellium is not installed; rerun setup and opt in to the experimental Jellium client." >&2
    exit 1
fi
printf '%s\n' "$APP_STATE_VALUE" > "$APP_STATE"
cleanup() {
    [[ -r "$APP_STATE" && "$(<"$APP_STATE")" == "$APP_STATE_VALUE" ]] && rm -f "$APP_STATE"
}
trap cleanup EXIT
(
    for _attempt in {1..60}; do
        window=$(xdotool search --onlyvisible --class net.nullsum.JelliumDesktop 2>/dev/null | tail -n 1 || true)
        if [[ -n "$window" ]]; then
            wmctrl -ir "$window" -b add,fullscreen
            exit
        fi
        sleep 0.25
    done
) &
"$APPIMAGE" --appimage-extract-and-run "$@"
EOF

cat > /usr/local/bin/launch-youtube << 'EOF'
#!/usr/bin/env bash
export DISPLAY="${DISPLAY:-:0}"
export XDG_RUNTIME_DIR="/run/user/$(id -u)"
APP_STATE="${XDG_RUNTIME_DIR}/tv-current-app"
APP_STATE_VALUE="youtube|$$"
printf '%s\n' "$APP_STATE_VALUE" > "$APP_STATE"
cleanup() {
    [[ -r "$APP_STATE" && "$(<"$APP_STATE")" == "$APP_STATE_VALUE" ]] && rm -f "$APP_STATE"
}
trap cleanup EXIT
if command -v vacuumtube >/dev/null 2>&1; then
    vacuumtube --start-fullscreen --fullscreen --no-window-decorations --force-device-scale-factor=1 --no-sandbox "$@"
elif [[ -x /opt/VacuumTube/vacuumtube ]]; then
    /opt/VacuumTube/vacuumtube --start-fullscreen --fullscreen --no-window-decorations --force-device-scale-factor=1 --no-sandbox "$@"
else
    chromium --kiosk --start-fullscreen --force-device-scale-factor=1 --app="https://www.youtube.com/tv" --user-agent="Mozilla/5.0 (SMART-TV; Linux; Tizen 6.0) AppleWebKit/537.36 (KHTML, like Gecko) SamsungBrowser/4.0 Chrome/85.0.4183.93 TV Safari/537.36" --ozone-platform=x11 --enable-features=VaapiVideoDecoder "$@"
fi
EOF
chmod +x /usr/local/bin/launch-jellyfin /usr/local/bin/launch-fladder /usr/local/bin/launch-kodi /usr/local/bin/launch-jellyfin-vue /usr/local/bin/launch-jellium /usr/local/bin/launch-youtube
