# --- Remove clients retired in favor of Fladder ---
JELLYFIN_DESKTOP_APP="org.jellyfin.JellyfinDesktop"
if flatpak info --system "$JELLYFIN_DESKTOP_APP" >/dev/null 2>&1; then
    log "Removing retired Jellyfin Desktop Flatpak..."
    if flatpak uninstall --system --assumeyes "$JELLYFIN_DESKTOP_APP" 2>&1 | tee -a "$LOG_FILE"; then
        ok "Jellyfin Desktop removed; its per-user data was left untouched."
    else
        warn "Jellyfin Desktop could not be removed."
    fi
fi

KODI_PACKAGES=()
for package in kodi kodi-bin kodi-data; do
    if dpkg-query -W -f='${db:Status-Status}' "$package" 2>/dev/null | grep -qx installed; then
        KODI_PACKAGES+=("$package")
    fi
done
if (( ${#KODI_PACKAGES[@]} > 0 )); then
    log "Removing retired Kodi client packages..."
    if apt-get remove -y "${KODI_PACKAGES[@]}" 2>&1 | tee -a "$LOG_FILE"; then
        ok "Kodi removed; shared dependencies and user settings were left untouched."
    else
        warn "Kodi could not be removed."
    fi
fi

if [[ -e /opt/jellium/JelliumDesktop.AppImage || -e /usr/local/sbin/tv-install-jellium ]]; then
    log "Removing retired Jellium client files..."
    rm -f /opt/jellium/JelliumDesktop.AppImage /opt/jellium/BUILD.txt /usr/local/sbin/tv-install-jellium
    rmdir /opt/jellium 2>/dev/null || true
    ok "Jellium launcher and installer removed."
fi
