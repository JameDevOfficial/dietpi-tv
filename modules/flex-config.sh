# --- 11. Configure Flex Launcher (aurora colors + submenu) ---
log "Updating Flex Launcher theme, app artwork, and Options submenu..."
FLEX_CFG_DIR="$TARGET_HOME/.config/flex-launcher"
ICON_DIR="$FLEX_CFG_DIR/assets/icons"
mkdir -p "$ICON_DIR" "$TARGET_HOME/.local/share/flex-launcher"

if [[ -d /usr/share/flex-launcher/assets && ! -d "$FLEX_CFG_DIR/assets/fonts" ]]; then
    cp -rn /usr/share/flex-launcher/assets/* "$FLEX_CFG_DIR/assets/" 2>/dev/null || true
fi

if ! command -v rsvg-convert >/dev/null 2>&1; then
    apt-get install -y --no-install-recommends librsvg2-bin 2>&1 | tee -a "$LOG_FILE"
fi

# Fetch pinned upstream SVGs and licenses, then install the PNGs Flex uses.
python3 - "$ICON_DIR" << 'PYEOF'
from concurrent.futures import ThreadPoolExecutor
from io import BytesIO
from pathlib import Path
import re
import subprocess
import sys
import tempfile

from PIL import Image, ImageDraw

ICON_DIR = Path(sys.argv[1])
SIMPLE = "simple-icons/simple-icons/b3462eb836aa9edbe197f11e8587875241f1b04c"
LUCIDE = "lucide-icons/lucide/f12b0de177fbc2a6795e99be065887e72b237123"
LIMUSIC = "SimoHypers/limusic/6b202168b2332ae38d9177e07cef9500eabc2a0d"
RAW = "https://raw.githubusercontent.com/"
ARTWORK = {
    # Local name: upstream path, logo color (None = upstream colors), tile color.
    "jellyfin": (f"{SIMPLE}/icons/jellyfin.svg", "#A9BBFF", "#221F47"),
    "youtube": (f"{SIMPLE}/icons/youtube.svg", "#FF313D", "#401E31"),
    "limusic": (f"{LIMUSIC}/ui/src/lib/assets/favicon.svg", None, "#173444"),
    "bluetooth": (f"{SIMPLE}/icons/bluetooth.svg", "#8BC1FF", "#172C52"),
    "vlc": (f"{SIMPLE}/icons/vlcmediaplayer.svg", "#FFA455", "#39282E"),
    "photos": (f"{LUCIDE}/icons/image.svg", "#FFE2B8", "#3B2A31"),
    "options": (f"{LUCIDE}/icons/layout-grid.svg", "#D1E6FF", "#192C45"),
    "apps": (f"{LUCIDE}/icons/shopping-bag.svg", "#DCCFFF", "#25263E"),
    "nanoleaf": (f"{LUCIDE}/icons/lightbulb.svg", "#F2C6E2", "#2B213E"),
    "sysinfo": (f"{LUCIDE}/icons/activity.svg", "#C1D8FF", "#192C45"),
    "wifi": (f"{LUCIDE}/icons/wifi.svg", "#ABE8D7", "#19303C"),
    "settings": (f"{LUCIDE}/icons/sliders-vertical.svg", "#CBD7FF", "#222B48"),
    "controls": (f"{LUCIDE}/icons/panel-right.svg", "#B4E2F3", "#1C2C42"),
    "updates": (f"{LUCIDE}/icons/download.svg", "#C9CBFF", "#222844"),
    "speedtest": (f"{LUCIDE}/icons/gauge.svg", "#B4E7DD", "#18323D"),
    "reboot": (f"{LUCIDE}/icons/rotate-cw.svg", "#B4E7DD", "#18323D"),
    "power": (f"{LUCIDE}/icons/power.svg", "#FFD2D6", "#362531"),
    "back": (f"{LUCIDE}/icons/arrow-left.svg", "#CFDDF2", "#222D40"),
}
LICENSES = {
    "simple-icons-CC0.txt": f"{SIMPLE}/LICENSE.md",
    "lucide-ISC-and-MIT.txt": f"{LUCIDE}/LICENSE",
    "limusic-GPL-3.0.txt": f"{LIMUSIC}/LICENSE",
}


def fetch(relative_url):
    return subprocess.check_output(
        ["curl", "-fsSL", "--retry", "2", "--max-time", "25", RAW + relative_url],
        timeout=85,
    )


def render_logo(source, url, color):
    if color and url.startswith(LUCIDE):
        source = source.replace(b'currentColor', color.encode("ascii"))
    elif color:
        source = re.sub(rb"<svg\b", b'<svg fill="' + color.encode("ascii") + b'"', source, count=1)
    encoded = subprocess.check_output(
        ["rsvg-convert", "--width", "144", "--height", "144", "--keep-aspect-ratio"],
        input=source, timeout=10,
    )
    with Image.open(BytesIO(encoded)) as image:
        return image.convert("RGBA")


def install_icons(staging, sources):
    originals = ICON_DIR.parent / "artwork-source"
    originals.mkdir(parents=True, exist_ok=True)
    credit = [
        "Third-party Flex Launcher artwork",
        "Jellyfin, YouTube, Bluetooth and VLC: Simple Icons (CC0; trademarks remain their owners').",
        "Menu icons: Lucide (ISC, with Feather components under MIT).",
        "LiMusic: upstream LiMusic favicon (GPL-3.0).",
        "Original SVGs and license texts are included here. Tiles and focus outlines are added locally.",
        "",
    ]
    for name, (url, color, tile_color) in ARTWORK.items():
        logo = render_logo(sources[url], url, color)
        tile = Image.new("RGBA", (256, 256))
        draw = ImageDraw.Draw(tile)
        draw.rounded_rectangle((13, 13, 242, 242), radius=39, fill=tile_color, outline="#4A617D", width=2)
        tile.alpha_composite(logo, ((256-logo.width)//2, (256-logo.height)//2))
        selected = Image.new("RGBA", tile.size)
        ImageDraw.Draw(selected).rounded_rectangle((3, 3, 252, 252), radius=48, outline="#F5FAFF", width=5)
        selected = Image.alpha_composite(selected, tile)
        for image, suffix in ((tile, ""), (selected, "_selected")):
            path = staging / f"{name}{suffix}.png"
            image.save(path)
            path.replace(ICON_DIR / path.name)
        original = staging / f"{name}.svg"
        original.write_bytes(sources[url])
        original.replace(originals / original.name)
        credit.append(f"{name}.svg: {RAW}{url}")
    for name, url in LICENSES.items():
        path = staging / name
        path.write_bytes(sources[url])
        path.replace(originals / name)
    attribution = staging / "ATTRIBUTION.txt"
    attribution.write_text("\n".join(credit) + "\n")
    attribution.replace(originals / attribution.name)


urls = [data[0] for data in ARTWORK.values()] + list(LICENSES.values())
with ThreadPoolExecutor(max_workers=6) as pool:
    sources = dict(zip(urls, pool.map(fetch, urls)))
with tempfile.TemporaryDirectory(prefix=".artwork-", dir=ICON_DIR) as staging:
    install_icons(Path(staging), sources)
PYEOF

FONT_PATH="$FLEX_CFG_DIR/assets/fonts/Inter-Regular.ttf"
[[ -f "$FONT_PATH" ]] || FONT_PATH=$(fc-match -f '%{file}' sans-serif)

MAIN_APP_ENTRIES=()
MAIN_APP_INDEX=1
if flatpak info --system nl.jknaapen.fladder >/dev/null 2>&1; then
    MAIN_APP_ENTRIES+=("Entry${MAIN_APP_INDEX}=Jellyfin;${ICON_DIR}/jellyfin.png;/usr/local/bin/launch-fladder")
    MAIN_APP_INDEX=$((MAIN_APP_INDEX + 1))
fi
if command -v vacuumtube >/dev/null 2>&1 || [[ -x /opt/VacuumTube/vacuumtube ]] || command -v chromium >/dev/null 2>&1 || command -v chromium-browser >/dev/null 2>&1; then
    MAIN_APP_ENTRIES+=("Entry${MAIN_APP_INDEX}=YouTube;${ICON_DIR}/youtube.png;/usr/local/bin/launch-youtube")
    MAIN_APP_INDEX=$((MAIN_APP_INDEX + 1))
fi
if [[ -x "$TARGET_HOME/.local/lib/tv-limusic/limusic-native" && -x "$TARGET_HOME/.local/lib/tv-limusic/limusic-login" ]]; then
    MAIN_APP_ENTRIES+=("Entry${MAIN_APP_INDEX}=LiMusic;${ICON_DIR}/limusic.png;/usr/local/bin/launch-limusic")
    MAIN_APP_INDEX=$((MAIN_APP_INDEX + 1))
fi
if [[ -x /usr/bin/bluealsa-aplay ]] && systemctl is-enabled --quiet bluealsa.service; then
    MAIN_APP_ENTRIES+=("Entry${MAIN_APP_INDEX}=Bluetooth;${ICON_DIR}/bluetooth.png;/usr/local/bin/launch-bluetooth-audio")
    MAIN_APP_INDEX=$((MAIN_APP_INDEX + 1))
fi
if [[ -x /usr/bin/vlc ]]; then
    MAIN_APP_ENTRIES+=("Entry${MAIN_APP_INDEX}=VLC;${ICON_DIR}/vlc.png;/usr/local/bin/launch-vlc")
    MAIN_APP_INDEX=$((MAIN_APP_INDEX + 1))
fi
if [[ -x /usr/bin/feh ]]; then
    MAIN_APP_ENTRIES+=("Entry${MAIN_APP_INDEX}=Photos;${ICON_DIR}/photos.png;/usr/local/bin/launch-photos")
fi

MAIN_APP_MENU=$(python3 - "$TARGET_HOME" "${MAIN_APP_ENTRIES[@]}" << 'PYEOF'
import json
from pathlib import Path
import re
import sys
import tempfile

sys.path.insert(0, "/usr/local/lib")
from tv_wallpaper import read_config, section_span


def read_list(path):
    try:
        values = json.loads(read_config(path)[0])
    except (OSError, ValueError):
        return []
    return values if isinstance(values, list) else []


home = Path(sys.argv[1])
flex_dir = home / ".config/flex-launcher"
manifest = flex_dir / "available-apps.json"
hidden_path = home / ".config/dietpi-tv/hidden-apps.json"
try:
    hidden = json.loads(read_config(hidden_path)[0])
    if not isinstance(hidden, list) or not all(
        isinstance(command, str) and re.fullmatch(r"/[^\s;]+", command) for command in hidden
    ):
        hidden = None
except FileNotFoundError:
    hidden = []
except (OSError, ValueError):
    hidden = None

# The installation probes own the bundled tiles. Preserve custom app tiles
# from both the old Home menu and the manifest left by the app store.
stock = {f"/usr/local/bin/launch-{name}" for name in
         ("fladder", "youtube", "limusic", "bluetooth-audio", "vlc", "photos")}
settings = {f"/usr/local/bin/tv-{name}" for name in
            ("app-store", "nanoleaf", "sysinfo", "wifi", "av-settings", "overlay.py", "updates", "speed-test")}
try:
    config = read_config(flex_dir / "config.ini")[0].splitlines()
    span = section_span(config, "Main")
    old_menu = config[span[0]:span[1]] if span else None
except (OSError, ValueError):
    old_menu = None

app_entry = re.compile(r"\s*Entry\d+=([^;]+;[^;]*;[ \t]*(/[^;\s]+))[ \t]*")
apps = {}
for line in [*sys.argv[2:], *(old_menu or []), *read_list(manifest)]:
    if not isinstance(line, str) or "\n" in line or "\r" in line:
        continue
    if entry := app_entry.fullmatch(line):
        apps.setdefault(entry[2], entry[1])

installed = {entry.rsplit(";", 1)[1] for entry in sys.argv[2:]}
excluded = (stock - installed) | settings
apps = {command: entry for command, entry in apps.items() if command not in excluded}
inventory = [f"Entry{index}={entry}" for index, entry in enumerate(apps.values(), start=1)]

fd, temporary = tempfile.mkstemp(dir=flex_dir, prefix=".available-apps-")
pending = Path(temporary)
try:
    with open(fd, "w", encoding="utf-8") as file:
        json.dump(inventory, file, ensure_ascii=False, indent=2)
        file.write("\n")
    pending.replace(manifest)
finally:
    pending.unlink(missing_ok=True)

if hidden is None and old_menu is not None:
    # A corrupt preference file must not make previously hidden tiles visible.
    # Keep the existing selection while still refreshing the full inventory.
    old_visible = {entry[2] for line in old_menu if (entry := app_entry.fullmatch(line))}
    hidden = apps.keys() - old_visible
visible = [entry for command, entry in apps.items() if command not in (hidden or ())]
visible.append(f"Options;{flex_dir}/assets/icons/options.png;:submenu Options")
for index, entry in enumerate(visible, start=1):
    print(f"Entry{index}={entry}")
PYEOF
)

FLEX_THEME=$(python3 - "$FLEX_CFG_DIR/config.ini" << 'PYEOF'
import sys
sys.path.insert(0, "/usr/local/lib")
from tv_wallpaper import COLORS, accent, current, install_wallpapers, wallpaper_path

config = sys.argv[1]
name = current(config)
install_wallpapers(config)
print(f"{accent(name)}\nImage={wallpaper_path(name, config)}\nColor={COLORS[name]}")
PYEOF
)
FLEX_ACCENT=${FLEX_THEME%%$'\n'*}
FLEX_WALLPAPER=${FLEX_THEME#*$'\n'}
FLEX_CONFIG_TMP=$(mktemp "$FLEX_CFG_DIR/.config.ini.XXXXXX")
cat > "$FLEX_CONFIG_TMP" << EOF
[General]
DefaultMenu=Main
VSync=true
OnLaunch=Blank
WrapEntries=true
ResetOnBack=true
MouseSelect=false
InhibitOSScreensaver=true

[Background]
Mode=Image
${FLEX_WALLPAPER}
Overlay=false

[Layout]
MaxButtons=6
IconSize=192
IconSpacing=1.5%
VCenter=52%

[Titles]
Enabled=true
Font=${FONT_PATH}
FontSize=34
Color=${FLEX_ACCENT}
Opacity=100%
Shadows=false
OversizeMode=Shrink
Padding=16

[Highlight]
# Use each icon's _selected.png outline; Flex fills behind icon and title.
Enabled=false

[Scroll Indicators]
Enabled=true
FillColor=${FLEX_ACCENT}
OutlineSize=0
Opacity=100%

[Clock]
Enabled=true
ShowDate=true
Alignment=Right
Font=${FONT_PATH}
FontSize=54
Margin=10%
FontColor=#F5FAFF
TimeFormat=24hr
DateFormat=Little
IncludeWeekday=true

[Screensaver]
Enabled=false

[Hotkeys]
Hotkey1=#08;:back

[Main]
${MAIN_APP_MENU}

[Options]
Entry1=Apps;${ICON_DIR}/apps.png;/usr/local/bin/tv-app-store
Entry2=Nanoleaf LEDs;${ICON_DIR}/nanoleaf.png;/usr/local/bin/tv-nanoleaf
Entry3=System Info;${ICON_DIR}/sysinfo.png;/usr/local/bin/tv-sysinfo
Entry4=Wi-Fi;${ICON_DIR}/wifi.png;/usr/local/bin/tv-wifi
Entry5=Audio & UI;${ICON_DIR}/settings.png;/usr/local/bin/tv-av-settings
Entry6=Quick Controls;${ICON_DIR}/controls.png;/usr/local/bin/tv-overlay.py --toggle
Entry7=Updates;${ICON_DIR}/updates.png;/usr/local/bin/tv-updates
Entry8=Speed Test;${ICON_DIR}/speedtest.png;/usr/local/bin/tv-speed-test
Entry9=Reboot;${ICON_DIR}/reboot.png;sudo /usr/bin/systemctl reboot
Entry10=Power Off;${ICON_DIR}/power.png;sudo /usr/bin/systemctl poweroff
Entry11=Back;${ICON_DIR}/back.png;:back
EOF
mv -fT "$FLEX_CONFIG_TMP" "$FLEX_CFG_DIR/config.ini"

cat > /etc/sudoers.d/tv-power << EOF
${TARGET_USER} ALL=(ALL) NOPASSWD: /usr/bin/systemctl reboot, /usr/bin/systemctl poweroff, /usr/bin/systemctl restart getty@tty1, /bin/systemctl reboot, /bin/systemctl poweroff, /bin/systemctl restart getty@tty1, /usr/local/sbin/tv-wifi-apply, /usr/sbin/iw, /usr/sbin/rfkill, /usr/sbin/ip
EOF
chmod 440 /etc/sudoers.d/tv-power
