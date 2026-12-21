# --- Optional Jellium Desktop ARM64 nightly client ---
cat > /usr/local/sbin/tv-install-jellium << 'JELLIUM_INSTALL_EOF'
#!/usr/bin/env bash
set -Eeuo pipefail

REPOSITORY="andrewrabert/jellium-desktop"
API_ROOT="https://api.github.com/repos/${REPOSITORY}"
INSTALL_DIR="/opt/jellium"
APPIMAGE_PATH="${INSTALL_DIR}/JelliumDesktop.AppImage"

if [[ "$(uname -m)" != "aarch64" ]]; then
    echo "Jellium's ARM64 AppImage requires an aarch64 host." >&2
    exit 1
fi

for tool in curl jq python3 sha256sum install; do
    command -v "$tool" >/dev/null 2>&1 || {
        echo "Required command is missing: $tool" >&2
        exit 1
    }
done

if [[ $EUID -ne 0 ]]; then
    echo "Run this installer as root: sudo /usr/local/sbin/tv-install-jellium" >&2
    exit 1
fi

TMP_DIR=$(mktemp -d /var/tmp/jellium-install.XXXXXX)
STAGED_APPIMAGE=""
cleanup() {
    rm -rf "$TMP_DIR"
    [[ -z "$STAGED_APPIMAGE" ]] || rm -f "$STAGED_APPIMAGE"
}
trap cleanup EXIT

RUN_JSON=$(curl -fsSL --connect-timeout 20 --max-time 60 -H 'Accept: application/vnd.github+json' \
    -H 'X-GitHub-Api-Version: 2022-11-28' \
    "${API_ROOT}/actions/workflows/build-linux-appimage.yml/runs?branch=main&status=success&per_page=1")
RUN_ID=$(jq -er '.workflow_runs[0].id | numbers' <<< "$RUN_JSON")
ARTIFACTS_JSON=$(curl -fsSL --connect-timeout 20 --max-time 60 -H 'Accept: application/vnd.github+json' \
    -H 'X-GitHub-Api-Version: 2022-11-28' \
    "${API_ROOT}/actions/runs/${RUN_ID}/artifacts")
ARTIFACT=$(jq -er 'first(.artifacts[] | select(.name == "linux-appimage-aarch64" and .expired == false) | [.digest, .workflow_run.head_sha] | @tsv)' \\
    <<< "$ARTIFACTS_JSON") || {
    echo "No unexpired ARM64 Jellium build artifact was found for run ${RUN_ID}." >&2
    exit 1
}
IFS=$'\t' read -r ARTIFACT_DIGEST SOURCE_SHA <<< "$ARTIFACT"
if [[ ! "$ARTIFACT_DIGEST" =~ ^sha256:[0-9a-f]{64}$ ]]; then
    echo "GitHub did not provide a valid SHA-256 digest for the Jellium artifact." >&2
    exit 1
fi

ARCHIVE="${TMP_DIR}/jellium-aarch64.zip"
curl -fL --retry 3 --connect-timeout 20 --max-time 1800 \
    "https://nightly.link/${REPOSITORY}/workflows/build-linux-appimage/main/linux-appimage-aarch64.zip" \
    -o "$ARCHIVE"
EXPECTED_SHA256="${ARTIFACT_DIGEST#sha256:}"
ACTUAL_SHA256=$(sha256sum "$ARCHIVE" | awk '{print $1}')
if [[ "$ACTUAL_SHA256" != "$EXPECTED_SHA256" ]]; then
    echo "Jellium artifact SHA-256 mismatch; refusing to install." >&2
    exit 1
fi

install -d -m 0755 "$INSTALL_DIR"
STAGED_APPIMAGE=$(mktemp "${INSTALL_DIR}/.JelliumDesktop.AppImage.XXXXXX")
python3 - "$ARCHIVE" "$STAGED_APPIMAGE" << 'PYEOF'
import shutil
import stat
import sys
import zipfile

archive_path, output_path = sys.argv[1:]
with zipfile.ZipFile(archive_path) as archive:
    candidates = [item for item in archive.infolist()
                  if not item.is_dir() and item.filename.endswith(".AppImage")]
    if len(candidates) != 1:
        raise SystemExit(f"Expected one AppImage in artifact, found {len(candidates)}")
    item = candidates[0]
    mode = item.external_attr >> 16
    if stat.S_ISLNK(mode):
        raise SystemExit("Refusing to extract a symlink from the Jellium artifact")
    with archive.open(item) as source, open(output_path, "wb") as output:
        shutil.copyfileobj(source, output)
PYEOF

chmod 0755 "$STAGED_APPIMAGE"
mv -f "$STAGED_APPIMAGE" "$APPIMAGE_PATH"
STAGED_APPIMAGE=""
printf 'GitHub Actions run: %s\nSource commit: %s\nArtifact SHA-256: %s\n' \
    "$RUN_ID" "$SOURCE_SHA" "$EXPECTED_SHA256" > "${INSTALL_DIR}/BUILD.txt"
echo "Installed Jellium Desktop ARM64 nightly from commit ${SOURCE_SHA}."
JELLIUM_INSTALL_EOF
chmod 0755 /usr/local/sbin/tv-install-jellium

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
    read -rp "Install Fladder (ARM64 Flatpak) for client testing? (y/n) [n]: " FLADDER_ANSWER
    if [[ "$FLADDER_ANSWER" =~ ^[Yy]$ ]]; then
        INSTALL_FLADDER="true"
    fi
fi
if [[ "$INSTALL_FLADDER" == "true" ]]; then
    log "Installing Fladder from Flathub..."
    if install_flathub_app nl.jknaapen.fladder 2>&1 | tee -a "$LOG_FILE"; then
        ok "Fladder installed as a test client."
    else
        warn "Fladder installation failed; other clients remain available."
    fi
else
    skip "Fladder not requested."
fi

INSTALL_KODI_CLIENT="${INSTALL_KODI_CLIENT:-false}"
if [[ "$INSTALL_KODI_CLIENT" != "true" && "$NON_INTERACTIVE" == "false" ]]; then
    read -rp "Install Kodi for Jellyfin add-on testing? (y/n) [n]: " KODI_ANSWER
    if [[ "$KODI_ANSWER" =~ ^[Yy]$ ]]; then
        INSTALL_KODI_CLIENT="true"
    fi
fi
if [[ "$INSTALL_KODI_CLIENT" == "true" ]]; then
    if command -v kodi >/dev/null 2>&1; then
        skip "Kodi is already installed."
    elif apt-cache show kodi >/dev/null 2>&1; then
        log "Installing Kodi from the configured Debian/DietPi repositories..."
        if apt-get install -y --no-install-recommends kodi 2>&1 | tee -a "$LOG_FILE"; then
            ok "Kodi installed; add Jellyfin for Kodi or JellyCon on first launch."
        else
            warn "Kodi installation failed; other clients remain available."
        fi
    else
        warn "Kodi is unavailable from the configured apt repositories; skipping it."
    fi
else
    skip "Kodi client not requested."
fi

INSTALL_JELLIUM="${INSTALL_JELLIUM:-false}"
if [[ "$INSTALL_JELLIUM" != "true" && "$NON_INTERACTIVE" == "false" ]]; then
    echo "Jellium is an unofficial nightly ARM64 client; its download is about 350 MB and needs additional temporary disk space."
    read -rp "Install/update it as an optional Jellyfin alternative? (y/n) [n]: " JELLIUM_ANSWER
    if [[ "$JELLIUM_ANSWER" =~ ^[Yy]$ ]]; then
        INSTALL_JELLIUM="true"
    fi
fi
if [[ "$INSTALL_JELLIUM" == "true" ]]; then
    log "Installing the latest verified Jellium Desktop ARM64 nightly..."
    if /usr/local/sbin/tv-install-jellium 2>&1 | tee -a "$LOG_FILE"; then
        ok "Jellium Desktop installed as an optional Jellyfin client."
    else
        warn "Jellium installation failed; the existing Jellyfin Desktop client remains available."
    fi
else
    skip "Jellium Desktop not requested; the existing Jellyfin Desktop install is unchanged."
fi
