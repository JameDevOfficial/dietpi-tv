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

# --- 6. Install Fladder as the primary Jellyfin client ---
FLADDER_APP="nl.jknaapen.fladder"
log "Ensuring Fladder is installed from Flathub..."
if flatpak remote-add --system --if-not-exists flathub https://flathub.org/repo/flathub.flatpakrepo; then
    if flatpak info --system "$FLADDER_APP" >/dev/null 2>&1; then
        skip "Fladder is already installed."
    elif flatpak install --system --assumeyes flathub "$FLADDER_APP" 2>&1 | tee -a "$LOG_FILE"; then
        ok "Fladder installed as the primary Jellyfin client."
    else
        warn "Fladder could not be installed; check network access to Flathub."
    fi
else
    warn "Flathub could not be configured; Fladder installation was skipped."
fi
