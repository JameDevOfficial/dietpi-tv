#!/usr/bin/env bash
set -Eeuo pipefail

SCRIPT_PATH="$(realpath "$0")"
PROJECT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
MODULE_DIR="$PROJECT_DIR/modules"
GITHUB_REPOSITORY="${TV_SETUP_GITHUB_REPOSITORY:-}"
INSTALLER_HOME="/usr/local/lib/dietpi-tv-setup"
VERSION_DIR="/usr/local/share/dietpi-tv-setup"
# BEGIN BUILT VERSION
INSTALLER_VERSION="${TV_SETUP_VERSION:-}"
if [[ -z "$INSTALLER_VERSION" ]]; then
    if command -v git >/dev/null 2>&1 && git -C "$PROJECT_DIR" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
        INSTALLER_TAG=$(git -C "$PROJECT_DIR" describe --tags --abbrev=0 2>/dev/null || true)
        INSTALLER_VERSION="${INSTALLER_TAG#v}"
    fi
    if [[ -z "$INSTALLER_VERSION" && -r "$VERSION_DIR/VERSION" ]]; then
        INSTALLER_VERSION=$(<"$VERSION_DIR/VERSION")
    fi
fi
INSTALLER_VERSION="${INSTALLER_VERSION:-0.0.0-dev}"
# END BUILT VERSION
LOG_FILE="/var/log/dietpi-tv-setup.log"
DIAG_FILE="/tmp/dietpi-tv-diagnostic.txt"
NON_INTERACTIVE=false
IN_APP_UPDATE=false
PRESERVE_SESSION_SETTINGS=false
SESSION_USER=""
IN_APP_UPDATE_CAPABILITY="preserve-session-v1"

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
CYAN='\033[0;36m'
NC='\033[0m'

log()  { echo -e "${BLUE}[INFO]${NC} $*" | tee -a "$LOG_FILE"; }
ok()   { echo -e "${GREEN}[OK]${NC}   $*" | tee -a "$LOG_FILE"; }
skip() { echo -e "${CYAN}[SKIP]${NC} $*" | tee -a "$LOG_FILE"; }
warn() { echo -e "${YELLOW}[WARN]${NC} $*" | tee -a "$LOG_FILE"; }
err() {
    if [[ "${CHECK_UPDATE:-false}" == "true" ]]; then
        printf '[ERR]  %s\n' "$*" >&2
    else
        echo -e "${RED}[ERR]${NC}  $*" | tee -a "$LOG_FILE" >&2
    fi
}

valid_session_user() {
    local username="${1:-}" uid
    [[ "$username" =~ ^[A-Za-z0-9_.-]+$ && "$username" != -* ]] || return 1
    uid=$(id -u "$username" 2>/dev/null) || return 1
    [[ "$uid" =~ ^[0-9]+$ && "$uid" != "0" ]]
}

download_supports_session_preserving_update() {
    grep -Fqx 'IN_APP_UPDATE_CAPABILITY="preserve-session-v1"' "$1"
}

verify_update_payload() {
    local installer="$1" checksum_file="$2" expected_checksum actual_checksum
    expected_checksum=$(awk 'NR == 1 { print $1 }' "$checksum_file")
    actual_checksum=$(sha256sum "$installer" | awk '{ print $1 }')
    if [[ ! "$expected_checksum" =~ ^[[:xdigit:]]{64}$ || "$expected_checksum" != "$actual_checksum" ]]; then
        err "Checksum verification failed for release ${LATEST_TAG}."
        return 1
    fi
    if [[ "$IN_APP_UPDATE" == "true" ]] \
       && ! download_supports_session_preserving_update "$installer"; then
        err "Release ${LATEST_VERSION} does not support session-preserving in-app updates. Use the interactive CLI update from an administrator terminal."
        return 1
    fi
}

resolve_github_repository() {
    local repository="${GITHUB_REPOSITORY:-}"
    if [[ -z "$repository" && -r "$VERSION_DIR/repository" ]]; then
        repository=$(<"$VERSION_DIR/repository")
    fi
    if [[ -z "$repository" && -d "$PROJECT_DIR/.git" ]] && command -v git >/dev/null 2>&1; then
        local remote
        remote=$(git -C "$PROJECT_DIR" remote get-url origin 2>/dev/null || true)
        remote="${remote%.git}"
        if [[ "$remote" =~ github\.com[:/]([^/]+/[^/]+)$ ]]; then
            repository="${BASH_REMATCH[1]}"
        fi
    fi
    repository="${repository%.git}"
    if [[ ! "$repository" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]]; then
        err "GitHub repository is not configured. Set TV_SETUP_GITHUB_REPOSITORY=OWNER/REPO."
        return 1
    fi
    printf '%s\n' "$repository"
}

fetch_latest_release() {
    local repository="$1"
    local include_prerelease="${2:-false}"
    local release_json release_metadata release_endpoint
    if ! command -v curl >/dev/null 2>&1 || ! command -v python3 >/dev/null 2>&1; then
        err "Update checks require curl and python3."
        return 1
    fi
    if [[ "$include_prerelease" == "true" ]]; then
        release_endpoint="https://api.github.com/repos/${repository}/releases?per_page=100"
    else
        release_endpoint="https://api.github.com/repos/${repository}/releases/latest"
    fi
    if ! release_json=$(curl -fsSL "$release_endpoint"); then
        err "Could not query GitHub releases for ${repository}."
        return 1
    fi
    if ! release_metadata=$(python3 -c '
import json
import re
import sys

releases = json.load(sys.stdin)
if not isinstance(releases, list):
    releases = [releases]
include_prerelease = sys.argv[1] == "true"
candidates = [
    release for release in releases
    if not release.get("draft") and (not include_prerelease or release.get("prerelease"))
]
release = next((item for item in candidates if include_prerelease and item.get("tag_name") == "nightly"), None)
if release is None and candidates:
    release = candidates[0]
assets = {asset.get("name"): asset for asset in (release or {}).get("assets", [])}
installer = assets.get("install.sh")
checksum = assets.get("install.sh.sha256")
tag = (release or {}).get("tag_name", "")
version = tag.removeprefix("v")
if tag == "nightly":
    match = re.search(r"(?m)^Installer version: ([0-9A-Za-z.-]+)$", (release or {}).get("body", ""))
    version = match.group(1) if match else ""
print(tag)
print(installer.get("browser_download_url", "") if installer else "")
print(checksum.get("browser_download_url", "") if checksum else "")
print(str(bool((release or {}).get("prerelease", False))).lower())
print(version)
' "$include_prerelease" <<< "$release_json"); then
        err "GitHub returned invalid release metadata."
        return 1
    fi
    LATEST_TAG="${release_metadata%%$'\n'*}"
    release_metadata="${release_metadata#*$'\n'}"
    LATEST_INSTALLER_URL="${release_metadata%%$'\n'*}"
    release_metadata="${release_metadata#*$'\n'}"
    LATEST_CHECKSUM_URL="${release_metadata%%$'\n'*}"
    release_metadata="${release_metadata#*$'\n'}"
    LATEST_IS_PRERELEASE="${release_metadata%%$'\n'*}"
    LATEST_VERSION="${release_metadata#*$'\n'}"
    if [[ ! "$LATEST_VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+([.-][0-9A-Za-z.-]+)?$ || "$LATEST_INSTALLER_URL" != https://github.com/*/releases/download/*/install.sh || "$LATEST_CHECKSUM_URL" != https://github.com/*/releases/download/*/install.sh.sha256 ]]; then
        err "No matching GitHub release with the expected installer assets was found."
        return 1
    fi
}

check_for_update() {
    local repository="$1"
    fetch_latest_release "$repository" "$USE_PRERELEASE" || return 1
    local installed_version="unknown"
    if [[ -r "$VERSION_DIR/VERSION" ]]; then
        installed_version=$(<"$VERSION_DIR/VERSION")
    fi
    if [[ "$installed_version" == "$LATEST_VERSION" ]]; then
        printf 'DietPi TV setup is up to date (%s).\n' "$installed_version"
    elif [[ "$installed_version" == "unknown" ]]; then
        printf 'Latest release: %s (this installation has no recorded version; run --update to upgrade it).\n' "$LATEST_VERSION"
    elif [[ "$LATEST_IS_PRERELEASE" == "true" ]]; then
        printf 'Pre-release available: %s (installed: %s).\n' "$LATEST_VERSION" "$installed_version"
    else
        printf 'Update available: %s (installed: %s).\n' "$LATEST_VERSION" "$installed_version"
    fi
}

update_installer() {
    local repository="$1"
    shift
    local temporary_directory temporary_installer checksum_file installed_version="unknown"
    fetch_latest_release "$repository" "$USE_PRERELEASE" || return 1
    if [[ -r "$VERSION_DIR/VERSION" ]]; then
        installed_version=$(<"$VERSION_DIR/VERSION")
    fi
    if [[ "$installed_version" == "$LATEST_VERSION" ]]; then
        printf 'DietPi TV setup is already at the latest release (%s).\n' "$installed_version"
        return 0
    fi
    if [[ $EUID -ne 0 ]]; then
        err "Please run updates as root: sudo $0 --update (or --update-nightly for nightly)."
        return 1
    fi
    mkdir -p "$INSTALLER_HOME"
    temporary_directory=$(mktemp -d "$INSTALLER_HOME/.update.XXXXXX")
    temporary_installer="$temporary_directory/install.sh"
    checksum_file="$temporary_directory/install.sh.sha256"
    if ! curl -fL --retry 3 "$LATEST_INSTALLER_URL" -o "$temporary_installer" \
       || ! curl -fL --retry 3 "$LATEST_CHECKSUM_URL" -o "$checksum_file"; then
        rm -rf "$temporary_directory"
        err "Could not download release ${LATEST_TAG}."
        return 1
    fi
    if ! verify_update_payload "$temporary_installer" "$checksum_file"; then
        rm -rf "$temporary_directory"
        return 1
    fi
    chmod 755 "$temporary_installer"
    local forwarded_args=() arg status
    if [[ "$IN_APP_UPDATE" == "true" ]]; then
        forwarded_args=(
            --non-interactive
            --preserve-session-settings
            "--session-user=${SESSION_USER}"
        )
    else
        for arg in "$@"; do
            [[ "$arg" == "--update" || "$arg" == "--update-nightly" || "$arg" == "--pre-release" || "$arg" == "--in-app-update" || "$arg" == --session-user=* ]] || forwarded_args+=("$arg")
        done
    fi
    if [[ "$LATEST_IS_PRERELEASE" == "true" ]]; then
        printf 'Starting DietPi TV setup pre-release %s...\n' "$LATEST_VERSION"
    else
        printf 'Starting DietPi TV setup %s...\n' "$LATEST_VERSION"
    fi
    if bash "$temporary_installer" "${forwarded_args[@]}"; then
        status=0
    else
        status=$?
    fi
    rm -rf "$temporary_directory"
    return "$status"
}

generate_diagnostic_report() {
    local target_user="${TARGET_USER:-dietpi}"
    local target_home
    local target_uid
    target_home=$(getent passwd "$target_user" | cut -d: -f6)
    [[ -n "$target_home" ]] || target_home="/home/$target_user"
    target_uid=$(id -u "$target_user" 2>/dev/null || echo "1000")

    {
        echo "==================== DIETPI TV DIAGNOSTIC REPORT ===================="
        echo "Timestamp: $(date -Iseconds)"
        echo "--- SYSTEM & AUDIO ---"
        uname -a || true
        cat /boot/dietpi/.version 2>/dev/null || cat /etc/os-release || true
        ls -la /dev/dri /dev/snd /dev/hidraw* "/run/user/${target_uid}" 2>&1 || true
        aplay -l 2>&1 || true
        sudo -u "$target_user" XDG_RUNTIME_DIR="/run/user/${target_uid}" pactl info 2>&1 | grep -E 'Server Name|Default Sink' || true
        grep -E 'vc4|kms|audio|wifi' /boot/firmware/config.txt /boot/config.txt 2>/dev/null || true

        echo -e "\n--- NANOLEAF USB & DAEMON ---"
        lsusb | grep -i 37fa || true
        cat "$target_home/.config/nanoleaf/config.json" 2>/dev/null || true

        echo -e "\n--- NETWORK & WIFI ---"
        ip -br addr 2>&1 || true
        /usr/sbin/iw dev 2>&1 || true
        /usr/sbin/rfkill list 2>&1 || true

        echo -e "\n--- DISPLAY & X11 ---"
        XAUTHORITY="$target_home/.Xauthority" DISPLAY=:0 xrandr 2>&1 || true
        cat /etc/X11/Xwrapper.config /etc/X11/xorg.conf.d/99-vc4.conf 2>&1 || true
        cat "$target_home/.Xresources" "$target_home/.xinitrc" 2>&1 || true
        grep -E '\(EE\)|\(WW\)|modeset|vc4' /var/log/Xorg.0.log "$target_home/.local/share/xorg/Xorg.0.log" 2>/dev/null | tail -n 30 || true

        echo -e "\n--- FLEX LAUNCHER ---"
        which flex-launcher 2>&1 || true
        cat "$target_home/.config/flex-launcher/config.ini" 2>&1 || true
        tail -n 30 "$target_home/.local/share/flex-launcher/flex-launcher.log" 2>/dev/null || true

        echo -e "\n--- APPS & CEC ---"
        dpkg -l | grep -E 'flex-launcher|vacuumtube|chromium|flatpak|openbox|picom|wmctrl|pipewire|libpam-systemd|cec-utils|xdotool|python3-tk|python3-hid|python3-pip|wpasupplicant|dhcpcd' || true
        flatpak list 2>&1 || true
        flatpak override --system --show nl.jknaapen.fladder 2>&1 || true
        pgrep -af 'Xorg|openbox|picom|pipewire|wireplumber|flex-launcher|cec-x11-bridge|nanoleaf-daemon|VacuumTube|fladder|chromium' || true

        echo -e "\n--- OVERLAY / CEC LOG ---"
        tail -n 50 /tmp/dietpi-tv-overlay.log 2>/dev/null || true

        echo -e "\n--- RECENT SETUP LOG ---"
        tail -n 30 "$LOG_FILE" 2>/dev/null || true
        echo "====================================================================="
    } > "$DIAG_FILE"

    warn "Diagnostic report saved to: $DIAG_FILE"
    cat "$DIAG_FILE"
}

on_error() {
    local line="$1"
    local cmd="$2"
    local code="$3"
    err "Setup failed at line $line (exit code $code): $cmd"
    generate_diagnostic_report
    exit "$code"
}

trap 'on_error $LINENO "$BASH_COMMAND" $?' ERR

UPDATE_REQUESTED=false
CHECK_UPDATE=false
USE_PRERELEASE=false
for arg in "$@"; do
    case "$arg" in
        --diagnose)
            generate_diagnostic_report
            exit 0
            ;;
        --non-interactive)
            NON_INTERACTIVE=true
            ;;
        --version)
            printf '%s\n' "$INSTALLER_VERSION"
            exit 0
            ;;
        --check-update)
            CHECK_UPDATE=true
            ;;
        --update)
            UPDATE_REQUESTED=true
            ;;
        --update-nightly)
            UPDATE_REQUESTED=true
            USE_PRERELEASE=true
            ;;
        --pre-release)
            USE_PRERELEASE=true
            ;;
        --in-app-update)
            IN_APP_UPDATE=true
            ;;
        --preserve-session-settings)
            PRESERVE_SESSION_SETTINGS=true
            ;;
        --session-user=*)
            SESSION_USER="${arg#--session-user=}"
            ;;
    esac
done

if [[ "$IN_APP_UPDATE" == "true" ]]; then
    if [[ "$UPDATE_REQUESTED" != "true" || "$CHECK_UPDATE" == "true" ]]; then
        err "In-app update mode must be combined with --update or --update-nightly."
        exit 2
    fi
    if ! valid_session_user "$SESSION_USER"; then
        err "In-app update mode requires a valid existing non-root --session-user account."
        exit 2
    fi
elif [[ -n "$SESSION_USER" ]]; then
    if [[ "$PRESERVE_SESSION_SETTINGS" != "true" ]]; then
        err "--session-user is only valid for in-app session-preserving updates."
        exit 2
    fi
fi

if [[ "$PRESERVE_SESSION_SETTINGS" == "true" ]]; then
    if [[ "$NON_INTERACTIVE" != "true" ]] || ! valid_session_user "$SESSION_USER"; then
        err "--preserve-session-settings requires --non-interactive and a valid existing non-root --session-user."
        exit 2
    fi
fi

if [[ "$CHECK_UPDATE" == "true" || "$UPDATE_REQUESTED" == "true" ]]; then
    if ! REPOSITORY=$(resolve_github_repository); then
        exit 1
    fi
    if [[ "$CHECK_UPDATE" == "true" ]]; then
        check_status=0
        check_for_update "$REPOSITORY" || check_status=$?
        exit "$check_status"
    fi
    update_installer "$REPOSITORY" "$@"
    exit $?
fi

if [[ $EUID -ne 0 ]]; then
    err "Please run this script as root: sudo $0"
    exit 1
fi

mkdir -p "$(dirname "$LOG_FILE")"
: > "$LOG_FILE"

source "$MODULE_DIR/legacy-user.sh"
source "$MODULE_DIR/platform.sh"
source "$MODULE_DIR/base-packages.sh"
source "$MODULE_DIR/media-apps.sh"
source "$MODULE_DIR/client-tests.sh"
source "$MODULE_DIR/shared-ui.sh"
source "$MODULE_DIR/nanoleaf.sh"
source "$MODULE_DIR/wifi-and-screens.sh"
source "$MODULE_DIR/update-screen.sh"
source "$MODULE_DIR/app-store.sh"
source "$MODULE_DIR/launchers.sh"
source "$MODULE_DIR/control-overlay.sh"
source "$MODULE_DIR/flex-config.sh"
source "$MODULE_DIR/x11-and-cec.sh"
source "$MODULE_DIR/session-finish.sh"
