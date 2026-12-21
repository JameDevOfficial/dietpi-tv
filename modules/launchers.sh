# --- 10. Create Fullscreen & 1080p-Scaled App Launch Wrappers ---
log "Updating application launch wrappers..."

cat > /usr/local/bin/launch-jellyfin << EOF
#!/usr/bin/env bash
export DISPLAY="\${DISPLAY:-:0}"
export XDG_RUNTIME_DIR="/run/user/\$(id -u)"
exec chromium --kiosk --start-fullscreen --force-device-scale-factor=1 --app="${JELLYFIN_URL}" --ozone-platform=x11 --enable-features=VaapiVideoDecoder --no-first-run --disable-infobars "\$@"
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

