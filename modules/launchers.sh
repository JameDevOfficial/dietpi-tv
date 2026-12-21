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
    for _attempt in {1..80}; do
        window=$(xdotool search --onlyvisible --class '.*[Ff]ladder.*' 2>/dev/null | tail -n 1 || true)
        if [[ -z "$window" ]]; then
            window=$(xdotool search --onlyvisible --name '.*[Ff]ladder.*' 2>/dev/null | tail -n 1 || true)
        fi
        if [[ -n "$window" ]]; then
            if wmctrl -ir "$window" -b add,fullscreen; then
                sleep 0.75
                wmctrl -ir "$window" -b add,fullscreen || true
                exit
            fi
        fi
        sleep 0.25
    done
    printf '%s Fladder fullscreen window not found. Visible windows:\n' "$(date -Is)" >> /tmp/dietpi-tv-fladder.log
    wmctrl -lxG >> /tmp/dietpi-tv-fladder.log 2>&1 || true
) &
flatpak run --system nl.jknaapen.fladder "$@"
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
rm -f /usr/local/bin/launch-kodi /usr/local/bin/launch-jellyfin-vue /usr/local/bin/launch-jellium
chmod +x /usr/local/bin/launch-jellyfin /usr/local/bin/launch-fladder /usr/local/bin/launch-youtube
