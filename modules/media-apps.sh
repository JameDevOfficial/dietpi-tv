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

# Media clients are optional and are installed from the runtime app store.
# Keeping this phase limited to Flex Launcher lets users choose clients after setup;
# existing Fladder, VacuumTube, and Chromium installations are left untouched.
