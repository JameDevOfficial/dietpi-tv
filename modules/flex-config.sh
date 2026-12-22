# --- 11. Configure Flex Launcher (wallpaper colors + submenu) ---
log "Updating Flex Launcher theme, custom icons, and Options submenu..."
FLEX_CFG_DIR="$TARGET_HOME/.config/flex-launcher"
ICON_DIR="$FLEX_CFG_DIR/assets/icons"
mkdir -p "$FLEX_CFG_DIR" "$ICON_DIR" "$TARGET_HOME/.local/share/flex-launcher"

if [[ -d /usr/share/flex-launcher/assets && ! -d "$FLEX_CFG_DIR/assets/fonts" ]]; then
    cp -rn /usr/share/flex-launcher/assets/* "$FLEX_CFG_DIR/assets/" 2>/dev/null || true
fi

# The active artwork adds a focus ring around exactly the same tile.
python3 - "$ICON_DIR" << 'PYEOF'
import math
from pathlib import Path
import sys
import tempfile

from PIL import Image, ImageColor, ImageDraw

ICON_DIR = Path(sys.argv[1])
IVORY = "#F5FAFF"


def rounded_line(draw, points, color, width):
    draw.line(points, fill=color, width=width, joint="curve")
    radius = width // 2
    for x, y in (points[0], points[-1]):
        draw.ellipse((x-radius, y-radius, x+radius, y+radius), fill=color)


def glyph(draw, name, accent, base):
    if name == "jellyfin":
        rounded_line(draw, [(70, 165), (121, 67), (130, 59), (139, 67), (189, 165), (184, 172)],
                     accent, 12)
        rounded_line(draw, [(184, 172), (76, 172), (70, 165)], "#74D4FF", 12)
        draw.polygon([(130, 103), (101, 154), (159, 154)], fill=IVORY)
    elif name == "youtube":
        draw.rounded_rectangle((58, 84, 198, 179), radius=28, fill="#991A40")
        draw.rounded_rectangle((58, 76, 198, 170), radius=28, fill=accent)
        draw.arc((67, 83, 124, 138), start=181, end=264, fill="#FFABB1", width=4)
        draw.polygon([(115, 98), (115, 148), (157, 123)], fill=IVORY)
    elif name == "limusic":
        draw.ellipse((61, 61, 195, 195), fill="#194850", outline=accent, width=7)
        draw.arc((74, 74, 182, 182), 189, 267, fill="#519B9C", width=3)
        draw.arc((74, 74, 182, 182), 8, 84, fill="#519B9C", width=3)
        draw.ellipse((96, 128, 130, 156), fill=IVORY)
        rounded_line(draw, [(124, 142), (124, 93), (154, 104)], IVORY, 11)
    elif name == "bluetooth":
        draw.ellipse((63, 63, 193, 193), fill="#1B3B77", outline="#4F74BD", width=4)
        rounded_line(draw, [(94, 100), (159, 156), (126, 181), (126, 75), (159, 100), (94, 156)], accent, 10)
        rounded_line(draw, [(126, 75), (159, 100), (126, 129)], IVORY, 9)
    elif name == "vlc":
        draw.rounded_rectangle((62, 170, 194, 185), radius=6, fill="#B96324")
        draw.rounded_rectangle((62, 164, 194, 179), radius=6, fill=accent)
        draw.polygon([(122, 62), (135, 62), (171, 170), (85, 170)], fill=accent)
        draw.polygon([(130, 62), (135, 62), (171, 170), (145, 170)], fill="#DA691F")
        draw.polygon([(112, 90), (145, 90), (151, 110), (105, 110)], fill=IVORY)
        draw.polygon([(99, 128), (157, 128), (164, 149), (92, 149)], fill=IVORY)
    elif name == "options":
        for angle in range(0, 360, 45):
            rad = math.radians(angle)
            unit_x, unit_y = math.cos(rad), math.sin(rad)
            rounded_line(draw, [(128+46*unit_x, 128+46*unit_y), (128+64*unit_x, 128+64*unit_y)], accent, 18)
        draw.ellipse((75, 75, 181, 181), fill=accent)
        draw.ellipse((99, 99, 157, 157), fill=base)
        draw.ellipse((112, 112, 144, 144), fill=IVORY)
    elif name == "apps":
        draw.arc((99, 57, 157, 122), 180, 360, fill=IVORY, width=11)
        draw.rounded_rectangle((66, 92, 190, 184), radius=17, fill=accent)
        draw.rounded_rectangle((76, 103, 180, 174), radius=12, fill="#564886")
        rounded_line(draw, [(111, 139), (145, 139)], IVORY, 10)
        rounded_line(draw, [(128, 122), (128, 156)], IVORY, 10)
    elif name == "nanoleaf":
        for points, color in [
            ([(125, 62), (92, 119), (158, 119)], accent),
            ([(87, 128), (55, 184), (120, 184)], "#85D6F8"),
            ([(164, 128), (132, 184), (197, 184)], "#FFC892"),
            ([(97, 128), (155, 128), (126, 179)], "#C7AFEF"),
        ]:
            draw.polygon(points, fill=color)
    elif name == "sysinfo":
        for offset in (91, 115, 139, 163):
            rounded_line(draw, [(offset, 67), (offset, 86)], accent, 7)
            rounded_line(draw, [(offset, 169), (offset, 189)], accent, 7)
        draw.rounded_rectangle((65, 80, 191, 176), radius=17, fill="#254A68", outline=accent, width=7)
        rounded_line(draw, [(81, 132), (101, 132), (115, 108), (132, 146), (144, 122), (172, 122)], IVORY, 7)
    elif name == "wifi":
        for radius, color in ((84, "#459E85"), (59, accent), (34, IVORY)):
            draw.arc((128-radius, 159-radius, 128+radius, 159+radius), 224, 316, fill=color, width=12)
        draw.ellipse((118, 149, 138, 169), fill=IVORY)
    elif name == "settings":
        for x, knob in ((84, 100), (128, 148), (172, 118)):
            rounded_line(draw, [(x, 65), (x, 189)], "#73A0CE", 8)
            draw.rounded_rectangle((x-16, knob-13, x+16, knob+13), radius=8, fill=accent)
            rounded_line(draw, [(x-6, knob), (x+6, knob)], IVORY, 4)
    elif name == "controls":
        draw.rounded_rectangle((58, 75, 198, 180), radius=17, fill="#214C5E", outline=accent, width=7)
        draw.rounded_rectangle((137, 88, 185, 167), radius=9, fill=accent)
        for y, end in [(106, 113), (126, 103), (146, 117)]:
            rounded_line(draw, [(76, y), (end, y)], IVORY, 6)
        for y in (108, 128, 148):
            draw.ellipse((156, y-3, 166, y+3), fill=base)
    elif name == "updates":
        draw.rounded_rectangle((68, 136, 188, 182), radius=12, fill="#443F76")
        rounded_line(draw, [(75, 146), (75, 174), (181, 174), (181, 146)], IVORY, 9)
        rounded_line(draw, [(128, 65), (128, 145)], accent, 12)
        rounded_line(draw, [(101, 119), (128, 146), (155, 119)], accent, 12)
    elif name == "reboot":
        draw.arc((68, 68, 188, 188), 35, 321, fill=accent, width=12)
        draw.polygon([(154, 98), (190, 96), (186, 60)], fill=IVORY)
        draw.ellipse((117, 117, 139, 139), fill="#4A9388")
    elif name == "power":
        draw.arc((69, 73, 187, 191), 315, 225, fill=accent, width=15)
        rounded_line(draw, [(128, 62), (128, 127)], IVORY, 14)
    elif name == "back":
        draw.rounded_rectangle((116, 68, 185, 188), radius=15, outline="#526A8D", width=8)
        rounded_line(draw, [(170, 128), (72, 128)], accent, 12)
        rounded_line(draw, [(103, 96), (71, 128), (103, 160)], IVORY, 12)


def make_tile(name, hex_base, accent, staging):
    base = ImageColor.getrgb(hex_base)
    tint = ImageColor.getrgb(accent)
    tile = Image.new("RGB", (128, 128))
    for y in range(128):
        for x in range(128):
            illumination = .43 * math.exp(-(((x-28)/87)**2 + ((y-6)/73)**2))
            tile.putpixel((x, y), tuple(round(d + (light - d)*illumination) for d, light in zip(base, tint)))
    tile = tile.resize((256, 256), Image.Resampling.BICUBIC).convert("RGBA")
    mask = Image.new("L", tile.size)
    ImageDraw.Draw(mask).rounded_rectangle((13, 13, 242, 242), radius=39, fill=255)
    tile.putalpha(mask)
    # Apply the translucent edge separately so all tile pixels stay opaque.
    edge = Image.new("RGBA", tile.size)
    ImageDraw.Draw(edge).rounded_rectangle((14, 14, 241, 241), radius=38, outline=(*tint, 105), width=2)
    tile = Image.alpha_composite(tile, edge)
    glyph(ImageDraw.Draw(tile), name, accent, hex_base)
    selected = Image.new("RGBA", tile.size)
    outline = ImageDraw.Draw(selected)
    outline.rounded_rectangle((3, 3, 252, 252), radius=48, outline=IVORY, width=5)
    selected = Image.alpha_composite(selected, tile)
    for image, suffix in ((tile, ""), (selected, "_selected")):
        filename = f"{name}{suffix}.png"
        image.save(staging / filename)
        (staging / filename).replace(ICON_DIR / filename)


PALETTE = [
    ("jellyfin", "#241B4D", "#B6A1FF"),
    ("youtube", "#481827", "#F54A63"),
    ("limusic", "#133D3E", "#85E8C9"),
    ("bluetooth", "#1B2A56", "#91C8FF"),
    ("vlc", "#4A2A21", "#FFA357"),
    ("options", "#263447", "#A8BCCF"),
    ("apps", "#2D2555", "#B9A6FF"),
    ("nanoleaf", "#432838", "#F4A8B6"),
    ("sysinfo", "#23354C", "#92CDFF"),
    ("wifi", "#173B35", "#9CE3C5"),
    ("settings", "#263450", "#A3C5FF"),
    ("controls", "#183B46", "#88DBE0"),
    ("updates", "#2D3050", "#C0B6FF"),
    ("reboot", "#1B3B3B", "#9EE5CB"),
    ("power", "#482632", "#FFA0AC"),
    ("back", "#253044", "#B7C7E4"),
]
with tempfile.TemporaryDirectory(prefix=".artwork-", dir=ICON_DIR) as staging:
    for name, base, accent in PALETTE:
        make_tile(name, base, accent, Path(staging))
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
    MAIN_APP_ENTRIES+=("Entry${MAIN_APP_INDEX}=Bluetooth Audio;${ICON_DIR}/bluetooth.png;/usr/local/bin/launch-bluetooth-audio")
    MAIN_APP_INDEX=$((MAIN_APP_INDEX + 1))
fi
if [[ -x /usr/bin/vlc ]]; then
    MAIN_APP_ENTRIES+=("Entry${MAIN_APP_INDEX}=VLC;${ICON_DIR}/vlc.png;/usr/local/bin/launch-vlc")
    MAIN_APP_INDEX=$((MAIN_APP_INDEX + 1))
fi
MAIN_APP_ENTRIES+=("Entry${MAIN_APP_INDEX}=Options;${ICON_DIR}/options.png;:submenu Options")

FLEX_COLOR=$(python3 - "$FLEX_CFG_DIR/config.ini" << 'PYEOF'
import sys
sys.path.insert(0, "/usr/local/lib")
from tv_wallpaper import COLORS, current

print(COLORS[current(sys.argv[1])])
PYEOF
)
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
Mode=Color
Color=${FLEX_COLOR}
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
Color=#F5FAFF
Opacity=100%
Shadows=false
OversizeMode=Shrink
Padding=16

[Highlight]
# Flex 2.2 draws a filled highlight behind both artwork and text.
# Per-icon _selected.png artwork supplies a rounded outline instead.
Enabled=false

[Scroll Indicators]
Enabled=true
FillColor=#80E8DA
OutlineSize=0
Opacity=100%

[Clock]
Enabled=true
ShowDate=true
Alignment=Right
Font=${FONT_PATH}
FontSize=43
Margin=8%
FontColor=#F5FAFF
TimeFormat=24hr
IncludeWeekday=false

[Screensaver]
Enabled=false

[Hotkeys]
Hotkey1=#08;:back

[Main]
$(printf '%s\n' "${MAIN_APP_ENTRIES[@]}")

[Options]
Entry1=Apps;${ICON_DIR}/apps.png;/usr/local/bin/tv-app-store
Entry2=Nanoleaf LEDs;${ICON_DIR}/nanoleaf.png;/usr/local/bin/tv-nanoleaf
Entry3=System Info;${ICON_DIR}/sysinfo.png;/usr/local/bin/tv-sysinfo
Entry4=Wi-Fi;${ICON_DIR}/wifi.png;/usr/local/bin/tv-wifi
Entry5=Audio & UI;${ICON_DIR}/settings.png;/usr/local/bin/tv-av-settings
Entry6=Quick Controls;${ICON_DIR}/controls.png;/usr/local/bin/tv-overlay.py --toggle
Entry7=Updates;${ICON_DIR}/updates.png;/usr/local/bin/tv-updates
Entry8=Reboot;${ICON_DIR}/reboot.png;sudo /usr/bin/systemctl reboot
Entry9=Power Off;${ICON_DIR}/power.png;sudo /usr/bin/systemctl poweroff
Entry10=Back;${ICON_DIR}/back.png;:back
EOF
mv -fT "$FLEX_CONFIG_TMP" "$FLEX_CFG_DIR/config.ini"

cat > /etc/sudoers.d/tv-power << EOF
${TARGET_USER} ALL=(ALL) NOPASSWD: /usr/bin/systemctl reboot, /usr/bin/systemctl poweroff, /usr/bin/systemctl restart getty@tty1, /bin/systemctl reboot, /bin/systemctl poweroff, /bin/systemctl restart getty@tty1, /usr/local/sbin/tv-wifi-apply, /usr/sbin/iw, /usr/sbin/rfkill, /usr/sbin/ip
EOF
chmod 440 /etc/sudoers.d/tv-power
