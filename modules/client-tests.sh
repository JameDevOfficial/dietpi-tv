# --- Optional Fladder client and cleanup of retired test clients ---
install_flathub_app() {
    local app_id="$1"
    flatpak remote-add --system --if-not-exists flathub https://flathub.org/repo/flathub.flatpakrepo || return 1
    if flatpak info --system "$app_id" >/dev/null 2>&1; then
        flatpak update --system --assumeyes "$app_id"
    else
        flatpak install --system --assumeyes flathub "$app_id"
    fi
}

INSTALL_FLADDER="${INSTALL_FLADDER:-false}"
if [[ "$INSTALL_FLADDER" != "true" && "$NON_INTERACTIVE" == "false" ]]; then
    read -rp "Install/update Fladder (ARM64 Flatpak) for client testing? (y/n) [n]: " FLADDER_ANSWER
    if [[ "$FLADDER_ANSWER" =~ ^[Yy]$ ]]; then
        INSTALL_FLADDER="true"
    fi
fi
if [[ "$INSTALL_FLADDER" == "true" ]]; then
    log "Installing Fladder from Flathub..."
    if install_flathub_app nl.jknaapen.fladder 2>&1 | tee -a "$LOG_FILE"; then
        ok "Fladder installed as a test client."
    else
        warn "Fladder installation failed; Jellyfin Desktop remains available."
    fi
else
    skip "Fladder not requested."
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
        warn "Kodi could not be removed; its launcher will no longer be shown."
    fi
fi

if [[ -e /opt/jellium/JelliumDesktop.AppImage || -e /usr/local/sbin/tv-install-jellium ]]; then
    log "Removing retired Jellium client files..."
    rm -f /opt/jellium/JelliumDesktop.AppImage /opt/jellium/BUILD.txt /usr/local/sbin/tv-install-jellium
    rmdir /opt/jellium 2>/dev/null || true
    ok "Jellium launcher and installer removed."
fi
