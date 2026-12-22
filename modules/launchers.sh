# --- 10. Create Fullscreen & 1080p-Scaled App Launch Wrappers ---
log "Updating application launch wrappers..."


cat > /usr/local/bin/launch-fladder << 'EOF'
#!/usr/bin/env bash
export DISPLAY="${DISPLAY:-:0}"
export XDG_RUNTIME_DIR="/run/user/$(id -u)"
APP_STATE="${XDG_RUNTIME_DIR}/tv-current-app"
APP_STATE_VALUE="fladder|$$"
printf '%s\n' "$APP_STATE_VALUE" > "$APP_STATE"
cleanup() {
    [[ -r "$APP_STATE" && "$(<"$APP_STATE")" == "$APP_STATE_VALUE" ]] && rm -f "$APP_STATE"
}
trap cleanup EXIT
(
    for _attempt in {1..80}; do
        window=$(xdotool search --onlyvisible --class '.*[Ff]ladder.*' 2>/dev/null | tail -n 1 || true)
        if [[ -z "$window" ]]; then
            window=$(xdotool search --onlyvisible --name '.*[Ff]ladder.*' 2>/dev/null | tail -n 1 || true)
        fi
        if [[ -n "$window" ]]; then
            if wmctrl -ir "$window" -b add,fullscreen; then
                sleep 0.75
                wmctrl -ir "$window" -b add,fullscreen || true
                exit
            fi
        fi
        sleep 0.25
    done
    printf '%s Fladder fullscreen window not found. Visible windows:\n' "$(date -Is)" >> /tmp/dietpi-tv-fladder.log
    wmctrl -lxG >> /tmp/dietpi-tv-fladder.log 2>&1 || true
) &
flatpak run --system nl.jknaapen.fladder "$@"
EOF


cat > /usr/local/bin/tv-vacuumtube-sponsorblock-default << 'PYEOF'
#!/usr/bin/env python3
import json
import math
import os
import stat
import tempfile
from pathlib import Path


def parse_finite_float(value):
    parsed = float(value)
    if not math.isfinite(parsed):
        raise ValueError("non-finite JSON number")
    return parsed


def reject_nonstandard_constant(value):
    raise ValueError(f"non-standard JSON constant: {value}")


def configure_sponsorblock_default(config_directory):
    directory = Path(config_directory)
    config_path = directory / "config.json"
    legacy_path = directory / "state.json"
    config_exists = config_path.exists() or config_path.is_symlink()
    legacy_exists = legacy_path.exists() or legacy_path.is_symlink()

    # VacuumTube versions differ in how they migrate state.json when both files exist.
    if config_exists and legacy_exists:
        return False

    target = config_path if config_exists else legacy_path if legacy_exists else config_path
    if target.is_symlink():
        return False

    if target.exists():
        try:
            data = json.loads(
                target.read_text(encoding="utf-8"),
                parse_float=parse_finite_float,
                parse_constant=reject_nonstandard_constant,
            )
        except (OSError, ValueError):
            return False
        if not isinstance(data, dict) or "sponsorblock" in data:
            return False
        mode = stat.S_IMODE(target.stat().st_mode)
    else:
        directory.mkdir(parents=True, exist_ok=True, mode=0o700)
        data = {}
        mode = 0o600

    data["sponsorblock"] = True
    descriptor, temporary_path = tempfile.mkstemp(
        prefix=f".{target.name}.", dir=directory
    )
    try:
        with os.fdopen(descriptor, "w", encoding="utf-8") as config_file:
            json.dump(data, config_file, indent=2)
            config_file.write("\n")
            config_file.flush()
            os.fsync(config_file.fileno())
        os.chmod(temporary_path, mode)
        os.replace(temporary_path, target)
    finally:
        if os.path.exists(temporary_path):
            os.unlink(temporary_path)
    return True


def main():
    config_root = Path(os.environ.get("XDG_CONFIG_HOME") or Path.home() / ".config")
    try:
        configure_sponsorblock_default(config_root / "VacuumTube")
    except OSError:
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
PYEOF
chmod +x /usr/local/bin/tv-vacuumtube-sponsorblock-default

cat > /usr/local/bin/launch-youtube << 'EOF'
#!/usr/bin/env bash
export DISPLAY="${DISPLAY:-:0}"
export XDG_RUNTIME_DIR="/run/user/$(id -u)"
APP_STATE="${XDG_RUNTIME_DIR}/tv-current-app"
APP_STATE_VALUE="youtube|$$"
printf '%s\n' "$APP_STATE_VALUE" > "$APP_STATE"
cleanup() {
    [[ -r "$APP_STATE" && "$(<"$APP_STATE")" == "$APP_STATE_VALUE" ]] && rm -f "$APP_STATE"
}
trap cleanup EXIT
if command -v vacuumtube >/dev/null 2>&1; then
    /usr/local/bin/tv-vacuumtube-sponsorblock-default || true
    vacuumtube --start-fullscreen --fullscreen --no-window-decorations --force-device-scale-factor=1 --no-sandbox "$@"
elif [[ -x /opt/VacuumTube/vacuumtube ]]; then
    /usr/local/bin/tv-vacuumtube-sponsorblock-default || true
    /opt/VacuumTube/vacuumtube --start-fullscreen --fullscreen --no-window-decorations --force-device-scale-factor=1 --no-sandbox "$@"
else
    CHROMIUM=""
    if command -v chromium >/dev/null 2>&1; then
        CHROMIUM=$(command -v chromium)
    elif command -v chromium-browser >/dev/null 2>&1; then
        CHROMIUM=$(command -v chromium-browser)
    fi
    if [[ -n "$CHROMIUM" ]]; then
        "$CHROMIUM" --kiosk --start-fullscreen --force-device-scale-factor=1 --app="https://www.youtube.com/tv" --user-agent="Mozilla/5.0 (SMART-TV; Linux; Tizen 6.0) AppleWebKit/537.36 (KHTML, like Gecko) SamsungBrowser/4.0 Chrome/85.0.4183.93 TV Safari/537.36" --ozone-platform=x11 --enable-features=VaapiVideoDecoder "$@"
    else
        printf 'No supported YouTube client is installed. Open Options → Apps to install Chromium.\n' >&2
        exit 127
    fi
fi
EOF

cat > /usr/local/bin/launch-bluetooth-audio << 'EOF'
#!/usr/bin/env bash
export DISPLAY="${DISPLAY:-:0}"
export XDG_RUNTIME_DIR="/run/user/$(id -u)"
exec 9>"$XDG_RUNTIME_DIR/tv-bluetooth-pairing.lock" || exit 1
flock -n 9 || exit 0
exec /usr/local/bin/tv-bluetooth
EOF

cat > /usr/local/bin/launch-limusic << 'EOF'
#!/usr/bin/env bash
export DISPLAY="${DISPLAY:-:0}"
export XDG_RUNTIME_DIR="/run/user/$(id -u)"
player="$HOME/.local/lib/tv-limusic/limusic-native"
if [[ ! -x "$player" ]]; then
    printf 'LiMusic is not installed. Open Options → Apps to build it.\n' >&2
    exit 127
fi
APP_STATE="${XDG_RUNTIME_DIR}/tv-current-app"
APP_STATE_VALUE="limusic|$$"
printf '%s\n' "$APP_STATE_VALUE" > "$APP_STATE"
cleanup() {
    [[ -r "$APP_STATE" && "$(<"$APP_STATE")" == "$APP_STATE_VALUE" ]] && rm -f "$APP_STATE"
}
trap cleanup EXIT
"$player" "$@" &
player_pid=$!
(
    for _attempt in {1..80}; do
        kill -0 "$player_pid" 2>/dev/null || exit 0
        window=$(xdotool search --onlyvisible --all --pid "$player_pid" --name '[Ll]i[Mm]usic' 2>/dev/null | tail -n 1 || true)
        if [[ -n "$window" ]] && wmctrl -ir "$window" -b add,fullscreen; then
            exit 0
        fi
        sleep 0.25
    done
) &
wait "$player_pid"
EOF

cat > /usr/local/bin/launch-vlc << 'EOF'
#!/usr/bin/env bash
export DISPLAY="${DISPLAY:-:0}"
export XDG_RUNTIME_DIR="/run/user/$(id -u)"
if [[ ! -x /usr/bin/vlc ]]; then
    printf 'VLC is not installed. Open Options → Apps to install it.\n' >&2
    exit 127
fi
APP_STATE="${XDG_RUNTIME_DIR}/tv-current-app"
APP_STATE_VALUE="vlc|$$"
printf '%s\n' "$APP_STATE_VALUE" > "$APP_STATE"
cleanup() {
    [[ -r "$APP_STATE" && "$(<"$APP_STATE")" == "$APP_STATE_VALUE" ]] && rm -f "$APP_STATE"
}
trap cleanup EXIT
/usr/bin/vlc --intf qt --no-one-instance --no-qt-privacy-ask \
    --no-metadata-network-access --fullscreen -- "$@" &
player_pid=$!
if (( $# == 0 )); then
    (
        # Open the native local-file picker when VLC receives focus.
        for _attempt in {1..80}; do
            kill -0 "$player_pid" 2>/dev/null || exit 0
            window=$(xdotool getactivewindow 2>/dev/null)
            if [[ -n "$window" && $(xdotool getwindowpid "$window" 2>/dev/null) == "$player_pid" ]]; then
                xdotool key --clearmodifiers ctrl+o
                exit 0
            fi
            sleep 0.25
        done
    ) &
fi
wait "$player_pid"
EOF

rm -f /usr/local/bin/launch-jellyfin /usr/local/bin/launch-kodi /usr/local/bin/launch-jellyfin-vue /usr/local/bin/launch-jellium
chmod +x /usr/local/bin/launch-fladder /usr/local/bin/launch-youtube /usr/local/bin/launch-limusic /usr/local/bin/launch-bluetooth-audio /usr/local/bin/launch-vlc
