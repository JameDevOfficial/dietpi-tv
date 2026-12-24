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
    if [[ -n "${CHECKED_CHECKSUM:-}" && "$actual_checksum" != "$CHECKED_CHECKSUM" ]]; then
        err "The checked installer has changed. Check the channel again before applying."
        return 1
    fi
    # build-installer.sh replaces the marked source block with one literal assignment.
    # Stop at the end of the version header so bundled code cannot stand in for it.
    if [[ -n "${CHECKED_VERSION:-}" ]] && ! awk -v version="$CHECKED_VERSION" '
        /^INSTALLER_VERSION=/ {
            count++
            matches = ($0 == "INSTALLER_VERSION=\"" version "\"")
        }
        /^LOG_FILE=/ {
            header_end = 1
            exit
        }
        END { exit !(header_end && count == 1 && matches) }
    ' "$installer"; then
        err "The downloaded installer does not match the checked version. Check the channel again before applying."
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
    local repository="$1" channel="$2"
    local release_json release_metadata release_endpoint response http_status curl_status=0 metadata_status=0
    if ! command -v curl >/dev/null 2>&1 || ! command -v python3 >/dev/null 2>&1; then
        err "Update checks require curl and python3."
        return 1
    fi
    case "$channel" in
        stable) release_endpoint="releases/latest" ;;
        pre-release) release_endpoint="releases?per_page=100" ;;
        nightly) release_endpoint="releases/tags/nightly" ;;
    esac
    response=$(curl -q -sSL --proto-redir '=https' --max-time 15 -w $'\n%{http_code}' \
        "https://api.github.com/repos/${repository}/${release_endpoint}") || curl_status=$?
    if [[ "$curl_status" != 0 ]]; then
        case "$curl_status" in
            5) err "DNS could not resolve the proxy for GitHub. Check the proxy settings and DNS." ;;
            6) err "DNS lookup failed while reaching GitHub (api.github.com). Check the default route and DNS settings." ;;
            *) err "Could not reach GitHub releases for ${repository}." ;;
        esac
        return 1
    fi
    http_status="${response##*$'\n'}"
    release_json="${response%$'\n'*}"
    if [[ "$http_status" == 404 && "$channel" != "pre-release" ]]; then
        return 3
    elif [[ "$http_status" == 429 ]]; then
        err "GitHub API rate limit reached for ${repository} (HTTP ${http_status}). Wait before checking again."
        return 1
    elif [[ "$http_status" != 200 ]]; then
        err "Could not query GitHub releases for ${repository} (HTTP ${http_status})."
        return 1
    fi
    release_metadata=$(python3 -c '
import json
import re
import sys

releases = json.load(sys.stdin)
if not isinstance(releases, list):
    releases = [releases]
channel = sys.argv[1]
candidates = [release for release in releases if not release.get("draft")]
if channel == "stable":
    candidates = [r for r in candidates if not r.get("prerelease") and r.get("tag_name") != "nightly"]
elif channel == "pre-release":
    candidates = [r for r in candidates if r.get("prerelease") and r.get("tag_name") != "nightly"]
else:
    candidates = [r for r in candidates if r.get("prerelease") and r.get("tag_name") == "nightly"]
if not candidates:
    sys.exit(0)
release = candidates[0]
assets = {asset.get("name"): asset for asset in release.get("assets", [])}
installer = assets.get("install.sh")
checksum = assets.get("install.sh.sha256")
tag = release.get("tag_name", "")
if not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9.-]*", tag):
    sys.exit(1)
version = tag.removeprefix("v")
if tag == "nightly":
    match = re.search(r"(?m)^Installer version: ([0-9A-Za-z.-]+)\r?$", release.get("body") or "")
    version = match.group(1) if match else ""
base = f"https://github.com/{sys.argv[2]}/releases/download/{tag}"
if not installer or installer.get("browser_download_url") != f"{base}/install.sh":
    sys.exit(4)
if not checksum or checksum.get("browser_download_url") != f"{base}/install.sh.sha256":
    sys.exit(4)
print(f"{tag}\t{version}\t{base}/install.sh\t{base}/install.sh.sha256")
' "$channel" "$repository" <<< "$release_json" 2>/dev/null) || metadata_status=$?
    if [[ "$metadata_status" == 4 ]]; then
        err "The ${channel} release is missing its installer or checksum. Check again later."
        return 1
    elif [[ "$metadata_status" != 0 ]]; then
        err "GitHub returned invalid release metadata."
        return 1
    fi
    [[ -n "$release_metadata" ]] || return 3
    IFS=$'\t' read -r LATEST_TAG LATEST_VERSION LATEST_INSTALLER_URL LATEST_CHECKSUM_URL <<< "$release_metadata"
    if ! valid_update_version "$LATEST_VERSION"; then
        err "The ${channel} release has no valid installer version."
        return 1
    fi
}

valid_update_version() {
    [[ "$1" =~ ^[0-9]+\.[0-9]+\.[0-9]+([.-][0-9A-Za-z.-]+)?$ ]]
}

read_installed_version() {
    local version=""
    if [[ -r "$VERSION_DIR/VERSION" ]]; then
        version=$(<"$VERSION_DIR/VERSION")
    fi
    if valid_update_version "$version"; then
        printf '%s\n' "$version"
    else
        printf 'unknown\n'
    fi
}

no_release_message() {
    if [[ "$UPDATE_CHANNEL" == stable ]]; then
        printf 'No stable release is available. To opt in explicitly, use --pre-release or --nightly with --check-update or --update.\n'
    else
        printf 'No release is available on the %s channel.\n' "$UPDATE_CHANNEL"
    fi
}

check_for_update() {
    local repository="$1" installed_version status=0 checksum=""
    installed_version=$(read_installed_version)
    fetch_latest_release "$repository" "$UPDATE_CHANNEL" || status=$?
    if [[ "$status" == 3 ]]; then
        if [[ "$CHECK_DETAILS" == true ]]; then
            printf 'unavailable\t%s\n' "$installed_version"
        else
            no_release_message
        fi
    elif [[ "$status" != 0 ]]; then
        return "$status"
    elif [[ "$CHECK_DETAILS" == true ]]; then
        if [[ "$installed_version" == "$LATEST_VERSION" ]]; then
            printf 'current\t%s\t%s\n' "$installed_version" "$LATEST_VERSION"
        else
            if ! checksum=$(curl -q -fsSL --proto-redir '=https' --max-time 15 "$LATEST_CHECKSUM_URL" | awk 'NR == 1 { print $1 }') \
                || [[ ! "$checksum" =~ ^[0-9a-f]{64}$ ]]; then
                err "Could not read the checksum for ${UPDATE_CHANNEL} ${LATEST_VERSION}."
                return 1
            fi
            printf 'available\t%s\t%s\t%s\t%s\n' "$installed_version" "$LATEST_VERSION" "$LATEST_TAG" "$checksum"
        fi
    elif [[ "$installed_version" == "$LATEST_VERSION" ]]; then
        printf 'DietPi TV setup is up to date (%s).\n' "$installed_version"
    else
        printf '%s update available: %s (installed: %s).\n' "$UPDATE_CHANNEL" "$LATEST_VERSION" "$installed_version"
    fi
}

update_installer() (
    local repository="$1"
    shift
    local temporary_directory temporary_installer checksum_file installed_version lock_fd release_status=0
    printf 'Checking the %s channel again…\n' "$UPDATE_CHANNEL"
    fetch_latest_release "$repository" "$UPDATE_CHANNEL" || release_status=$?
    if [[ "$release_status" == 3 ]]; then
        if [[ "$IN_APP_UPDATE" == true ]]; then
            err "The checked release is no longer available. Check the channel again before applying."
        else
            no_release_message >&2
        fi
        return 1
    elif [[ "$release_status" != 0 ]]; then
        return "$release_status"
    fi
    if [[ "$IN_APP_UPDATE" == true && ( "$LATEST_TAG" != "$CHECKED_TAG" || "$LATEST_VERSION" != "$CHECKED_VERSION" ) ]]; then
        err "The checked release has changed to ${LATEST_VERSION}. Check the channel again before applying."
        return 1
    fi
    installed_version=$(read_installed_version)
    if [[ "$installed_version" == "$LATEST_VERSION" ]]; then
        printf 'DietPi TV setup is already at the latest release (%s).\n' "$installed_version"
        return 0
    fi
    if [[ $EUID -ne 0 ]]; then
        err "Please run updates as root: sudo $0 --update (add --pre-release or --nightly to opt in)."
        return 1
    fi
    if ! mkdir -p "$INSTALLER_HOME" || ! exec {lock_fd}>"$INSTALLER_HOME/.update.lock"; then
        err "Could not prepare the installer update directory."
        return 1
    fi
    if ! flock -n "$lock_fd"; then
        err "Another setup update is already running."
        return 1
    fi
    if [[ "$(read_installed_version)" == "$LATEST_VERSION" ]]; then
        printf 'DietPi TV setup is already at the latest release (%s).\n' "$LATEST_VERSION"
        return 0
    fi
    if ! temporary_directory=$(mktemp -d "$INSTALLER_HOME/.update.XXXXXX"); then
        err "Could not create a temporary installer download directory."
        return 1
    fi
    trap 'rm -rf -- "$temporary_directory"' EXIT
    temporary_installer="$temporary_directory/install.sh"
    checksum_file="$temporary_directory/install.sh.sha256"
    printf 'Downloading %s %s…\n' "$UPDATE_CHANNEL" "$LATEST_VERSION"
    if ! curl -q -fsSL --proto-redir '=https' --retry 3 --max-time 120 "$LATEST_INSTALLER_URL" -o "$temporary_installer" \
       || ! curl -q -fsSL --proto-redir '=https' --retry 3 --max-time 30 "$LATEST_CHECKSUM_URL" -o "$checksum_file"; then
        err "Could not download release ${LATEST_TAG}."
        return 1
    fi
    printf 'Verifying the downloaded installer…\n'
    if ! verify_update_payload "$temporary_installer" "$checksum_file"; then
        return 1
    fi
    local forwarded_args=() arg status
    if [[ "$IN_APP_UPDATE" == "true" ]]; then
        forwarded_args=(
            --non-interactive
            --preserve-session-settings
            "--session-user=${SESSION_USER}"
        )
    else
        for arg in "$@"; do
            case "$arg" in
                --update|--update-nightly|--pre-release|--nightly|--in-app-update|--session-user=*) ;;
                *) forwarded_args+=("$arg") ;;
            esac
        done
    fi
    printf 'Starting DietPi TV setup %s (%s channel)…\n' "$LATEST_VERSION" "$UPDATE_CHANNEL"
    if bash "$temporary_installer" "${forwarded_args[@]}" {lock_fd}>&-; then
        status=0
    else
        status=$?
    fi
    return "$status"
)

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
        echo "IPv4 default routes:"
        ip -4 route show default 2>&1 || true
        echo "IPv6 default routes:"
        ip -6 route show default 2>&1 || true
        echo "Configured nameservers:"
        grep -E '^[[:blank:]]*nameserver[[:blank:]]+' /etc/resolv.conf 2>&1 || true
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
UPDATE_CHANNEL=stable
CHECK_DETAILS=false
CHECKED_TAG=""
CHECKED_VERSION=""
CHECKED_CHECKSUM=""
WANTS_PRERELEASE=false
WANTS_NIGHTLY=false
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
        --check-details)
            CHECK_DETAILS=true
            ;;
        --update)
            UPDATE_REQUESTED=true
            ;;
        --update-nightly)
            UPDATE_REQUESTED=true
            WANTS_NIGHTLY=true
            ;;
        --nightly)
            WANTS_NIGHTLY=true
            ;;
        --pre-release)
            WANTS_PRERELEASE=true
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
        --checked-tag=*)
            CHECKED_TAG="${arg#*=}"
            ;;
        --checked-version=*)
            CHECKED_VERSION="${arg#*=}"
            ;;
        --checked-checksum=*)
            CHECKED_CHECKSUM="${arg#*=}"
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
    if [[ ! "$CHECKED_TAG" =~ ^[A-Za-z0-9][A-Za-z0-9.-]*$ || ! "$CHECKED_CHECKSUM" =~ ^[0-9a-f]{64}$ ]] \
        || ! valid_update_version "$CHECKED_VERSION"; then
        err "In-app updates require the tag, version and checksum from a successful channel check."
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

if [[ "$WANTS_PRERELEASE" == true && "$WANTS_NIGHTLY" == true ]]; then
    err "Select either --pre-release or --nightly, one channel at a time."
    exit 2
elif [[ "$WANTS_PRERELEASE" == true ]]; then
    UPDATE_CHANNEL=pre-release
elif [[ "$WANTS_NIGHTLY" == true ]]; then
    UPDATE_CHANNEL=nightly
fi

if [[ "$IN_APP_UPDATE" != true && -n "$CHECKED_TAG$CHECKED_VERSION$CHECKED_CHECKSUM" ]]; then
    err "Checked release arguments are only valid for in-app updates."
    exit 2
fi
if [[ "$CHECK_DETAILS" == true && "$CHECK_UPDATE" != true ]]; then
    err "--check-details requires --check-update."
    exit 2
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
    update_status=0
    update_installer "$REPOSITORY" "$@" || update_status=$?
    exit "$update_status"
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
source "$MODULE_DIR/tv-session.sh"
source "$MODULE_DIR/nanoleaf.sh"
source "$MODULE_DIR/wifi-and-screens.sh"
source "$MODULE_DIR/speed-test.sh"
source "$MODULE_DIR/update-screen.sh"
source "$MODULE_DIR/app-store.sh"
source "$MODULE_DIR/receivers.sh"
source "$MODULE_DIR/launchers.sh"
source "$MODULE_DIR/launcher-status.sh"
source "$MODULE_DIR/control-overlay.sh"
source "$MODULE_DIR/flex-config.sh"
source "$MODULE_DIR/x11-and-cec.sh"
source "$MODULE_DIR/session-finish.sh"
