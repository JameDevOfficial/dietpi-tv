# Clean up any leftover LiMusic files from earlier runs
dpkg --purge limusic limusic:amd64 2>/dev/null || true
rm -rf /opt/limusic /usr/local/bin/launch-limusic

# --- 1. Configuration ---
if [[ "${PRESERVE_SESSION_SETTINGS:-false}" == "true" ]]; then
    DEFAULT_USER="$SESSION_USER"
else
    DEFAULT_USER="dietpi"
    if ! id "$DEFAULT_USER" &>/dev/null; then
        DEFAULT_USER=$(awk -F: '$3 >= 1000 && $3 < 60000 {print $1; exit}' /etc/passwd)
    fi
fi
if [[ -z "$DEFAULT_USER" ]]; then
    err "No suitable TV user was found. Create a non-root user before running setup."
    exit 1
fi

if [[ "$NON_INTERACTIVE" == "false" ]]; then
    echo -e "${GREEN}=== DietPi TV Client Setup (1080p X11 + Flex Launcher + Jellyfin + YouTube + Nanoleaf + CEC) ===${NC}"
    read -rp "Linux user for the TV session [$DEFAULT_USER]: " INPUT_USER
    TARGET_USER="${INPUT_USER:-$DEFAULT_USER}"


    read -rp "Enable automatic boot straight into Flex Launcher on TTY1? (y/n) [y]: " ENABLE_AUTOSTART
    ENABLE_AUTOSTART="${ENABLE_AUTOSTART:-y}"
else
    if [[ "${PRESERVE_SESSION_SETTINGS:-false}" == "true" ]]; then
        TARGET_USER="$SESSION_USER"
        ENABLE_AUTOSTART="n"
    else
        TARGET_USER="$DEFAULT_USER"
        ENABLE_AUTOSTART="y"
    fi
fi

if [[ -z "$TARGET_USER" || "$TARGET_USER" == -* || "$TARGET_USER" == *[!a-zA-Z0-9_.-]* ]]; then
    err "Invalid Linux username: $TARGET_USER"
    exit 1
fi
if ! id "$TARGET_USER" &>/dev/null; then
    log "Creating user $TARGET_USER..."
    useradd -m -s /bin/bash -- "$TARGET_USER"
fi
TARGET_HOME=$(getent passwd "$TARGET_USER" | cut -d: -f6)
if [[ -z "$TARGET_HOME" || ! -d "$TARGET_HOME" ]]; then
    err "Could not resolve a home directory for $TARGET_USER."
    exit 1
fi
TARGET_UID=$(id -u "$TARGET_USER")
rm -f "$TARGET_HOME/.config/flex-launcher/assets/icons/limusic.png"
