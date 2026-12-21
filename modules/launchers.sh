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

