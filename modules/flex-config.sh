# --- 11. Configure Flex Launcher (Obsidian & Warm Amber Theme + Submenu) ---
log "Updating Flex Launcher theme, custom icons, and Options submenu..."
FLEX_CFG_DIR="$TARGET_HOME/.config/flex-launcher"
ICON_DIR="$FLEX_CFG_DIR/assets/icons"
mkdir -p "$FLEX_CFG_DIR" "$ICON_DIR" "$TARGET_HOME/.local/share/flex-launcher"

if [[ -d /usr/share/flex-launcher/assets && ! -d "$FLEX_CFG_DIR/assets/fonts" ]]; then
    cp -rn /usr/share/flex-launcher/assets/* "$FLEX_CFG_DIR/assets/" 2>/dev/null || true
fi

[[ -s "$ICON_DIR/jellyfin.png" ]] || curl -fsSL "https://raw.githubusercontent.com/jellyfin/jellyfin-ux/master/branding/SVG/icon-transparent.png" -o "$ICON_DIR/jellyfin.png" 2>/dev/null || true
[[ -s "$ICON_DIR/youtube.png" ]]  || curl -fsSL "https://upload.wikimedia.org/wikipedia/commons/thumb/0/09/YouTube_full-color_icon_%282017%29.svg/512px-YouTube_full-color_icon_%282017%29.svg.png" -o "$ICON_DIR/youtube.png" 2>/dev/null || true

# Regenerate cohesive Obsidian & Warm Amber pill icons for all Options tiles
rm -f "$ICON_DIR"/{options,nanoleaf,sysinfo,wifi,settings,reboot,power,back,jellium,fladder,limusic,bluetooth}.png
python3 - "$ICON_DIR" << 'PYEOF'
import math, os, sys
from PIL import Image, ImageDraw

icon_dir = sys.argv[1]

def make_tile(path, bg_fill, border_col, accent_col, shape):
    img = Image.new("RGBA", (256, 256), (0, 0, 0, 0))
    draw = ImageDraw.Draw(img)
    draw.rounded_rectangle([14, 14, 242, 242], radius=56, fill=bg_fill, outline=border_col, width=4)
    ivory = (244, 241, 234, 255)

    if shape == "jellyfin":
        draw.polygon([(128, 56), (68, 184), (188, 184)], fill=ivory)
        draw.polygon([(128, 96), (96, 164), (160, 164)], fill=bg_fill)
    elif shape == "youtube":
        draw.polygon([(104, 84), (104, 172), (176, 128)], fill=ivory)
    elif shape == "music":
        draw.ellipse([76, 148, 124, 196], fill=ivory)
        draw.ellipse([150, 130, 198, 178], fill=ivory)
        draw.line([(116, 172), (116, 64), (190, 82), (190, 154)], fill=accent_col, width=15, joint="curve")
    elif shape == "bluetooth":
        draw.line([(128, 48), (128, 208)], fill=accent_col, width=14)
        draw.line([(128, 48), (184, 96), (76, 160)], fill=ivory, width=14, joint="curve")
        draw.line([(128, 208), (184, 160), (76, 96)], fill=ivory, width=14, joint="curve")
    elif shape == "options":
        cx, cy = 128, 128
        for i in range(8):
            ang = math.radians(i * 45)
            draw.line([(cx + math.cos(ang)*42, cy + math.sin(ang)*42), (cx + math.cos(ang)*66, cy + math.sin(ang)*66)], fill=accent_col, width=16)
        draw.ellipse([84, 84, 172, 172], outline=ivory, width=16)
    elif shape == "nanoleaf":
        # Ambient light halo frame + glowing amber corners
        draw.rounded_rectangle([64, 78, 192, 178], radius=18, outline=ivory, width=12)
        for px, py in [(64, 78), (128, 62), (192, 78), (208, 128), (192, 178), (128, 194), (64, 178), (48, 128)]:
            draw.ellipse([px - 10, py - 10, px + 10, py + 10], fill=accent_col)
    elif shape == "sysinfo":
        draw.rounded_rectangle([66, 66, 190, 190], radius=34, outline=accent_col, width=12)
        draw.ellipse([119, 92, 137, 110], fill=ivory)
        draw.rounded_rectangle([120, 122, 136, 166], radius=6, fill=ivory)
    elif shape == "wifi":
        draw.arc([62, 78, 194, 210], start=225, end=315, fill=ivory, width=14)
        draw.arc([86, 104, 170, 188], start=225, end=315, fill=accent_col, width=14)
        draw.ellipse([117, 152, 139, 174], fill=ivory)
    elif shape == "settings":
        for y, kx in [(92, 104), (128, 156), (164, 116)]:
            draw.line([(72, y), (184, y)], fill=ivory, width=11)
            draw.ellipse([kx - 14, y - 14, kx + 14, y + 14], fill=accent_col)
    elif shape == "reboot":
        draw.arc([72, 72, 184, 184], start=30, end=330, fill=accent_col, width=16)
        draw.polygon([(176, 84), (194, 114), (158, 110)], fill=ivory)
    elif shape == "power":
        draw.arc([72, 72, 184, 184], start=310, end=230, fill=accent_col, width=16)
        draw.line([(128, 56), (128, 120)], fill=ivory, width=16)
    elif shape == "back":
        draw.line([(88, 128), (174, 128)], fill=ivory, width=16)
        draw.polygon([(74, 128), (118, 92), (118, 164)], fill=accent_col)

    img.save(path, "PNG")

# Keep Jellyfin & YouTube if downloaded cleanly; otherwise synthesize
for name, col, shp in [("jellyfin.png", (107, 79, 187, 255), "jellyfin"), ("youtube.png", (215, 38, 38, 255), "youtube")]:
    p = os.path.join(icon_dir, name)
    valid = False
    if os.path.exists(p) and os.path.getsize(p) > 500:
        try:
            with Image.open(p) as im:
                im.verify()
            valid = True
        except Exception:
            valid = False
    if not valid:
        make_tile(p, col, (255, 255, 255, 40), (255, 255, 255, 255), shp)

obsidian = (24, 24, 29, 255)
stroke   = (52, 52, 62, 255)
amber    = (245, 158, 11, 255)
mint     = (52, 211, 153, 255)
coral    = (248, 113, 113, 255)
stone    = (168, 162, 152, 255)

make_tile(os.path.join(icon_dir, "options.png"),  obsidian, stroke, amber, "options")
make_tile(os.path.join(icon_dir, "nanoleaf.png"), obsidian, stroke, amber, "nanoleaf")
make_tile(os.path.join(icon_dir, "sysinfo.png"),  obsidian, stroke, amber, "sysinfo")
make_tile(os.path.join(icon_dir, "wifi.png"),     obsidian, stroke, mint,  "wifi")
make_tile(os.path.join(icon_dir, "settings.png"), obsidian, stroke, amber, "settings")
make_tile(os.path.join(icon_dir, "reboot.png"),   obsidian, stroke, amber, "reboot")
make_tile(os.path.join(icon_dir, "power.png"),    obsidian, stroke, coral, "power")
make_tile(os.path.join(icon_dir, "back.png"),     obsidian, stroke, stone, "back")
make_tile(os.path.join(icon_dir, "limusic.png"),  obsidian, stroke, mint,  "music")
make_tile(os.path.join(icon_dir, "bluetooth.png"), obsidian, stroke, mint,  "bluetooth")
PYEOF

FONT_PATH="$FLEX_CFG_DIR/assets/fonts/OpenSans-Regular.ttf"
[[ -f "$FONT_PATH" ]] || FONT_PATH="/usr/share/flex-launcher/assets/fonts/OpenSans-Regular.ttf"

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
if command -v snap >/dev/null 2>&1 && snap list limusic >/dev/null 2>&1; then
    MAIN_APP_ENTRIES+=("Entry${MAIN_APP_INDEX}=LiMusic;${ICON_DIR}/limusic.png;/usr/local/bin/launch-limusic")
    MAIN_APP_INDEX=$((MAIN_APP_INDEX + 1))
fi
if dpkg-query -W -f='${db:Status-Status}' bluez 2>/dev/null | grep -qx 'installed' \
   && dpkg-query -W -f='${db:Status-Status}' libspa-0.2-bluetooth 2>/dev/null | grep -qx 'installed' \
   && dpkg-query -W -f='${db:Status-Status}' blueman 2>/dev/null | grep -qx 'installed' \
   && systemctl is-enabled --quiet bluetooth.service \
   && systemctl is-active --quiet bluetooth.service; then
    MAIN_APP_ENTRIES+=("Entry${MAIN_APP_INDEX}=Bluetooth Audio;${ICON_DIR}/bluetooth.png;/usr/local/bin/launch-bluetooth-audio")
    MAIN_APP_INDEX=$((MAIN_APP_INDEX + 1))
fi
MAIN_APP_ENTRIES+=("Entry${MAIN_APP_INDEX}=Options;${ICON_DIR}/options.png;:submenu Options")

cat > "$FLEX_CFG_DIR/config.ini" << EOF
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
Color=#0B0B0D
Overlay=false

[Layout]
MaxButtons=4
IconSize=256
IconSpacing=5%
VCenter=50%

[Titles]
Enabled=true
Font=${FONT_PATH}
FontSize=34
Color=#F4F1EA
Opacity=100%
Shadows=false
OversizeMode=Shrink
Padding=22

[Highlight]
Enabled=true
FillColor=#F59E0B
FillOpacity=20%
OutlineSize=2
OutlineColor=#F59E0B
CornerRadius=28
VPadding=30
HPadding=30

[Scroll Indicators]
Enabled=true
FillColor=#F59E0B
OutlineSize=0
Opacity=100%

[Clock]
Enabled=false

[Screensaver]
Enabled=false

[Hotkeys]
Hotkey1=#08;:back

[Main]
$(printf '%s\n' "${MAIN_APP_ENTRIES[@]}")

[Options]
Entry1=Apps;${ICON_DIR}/settings.png;/usr/local/bin/tv-app-store
Entry2=Nanoleaf LEDs;${ICON_DIR}/nanoleaf.png;/usr/local/bin/tv-nanoleaf
Entry3=System Info;${ICON_DIR}/sysinfo.png;/usr/local/bin/tv-sysinfo
Entry4=Wi-Fi;${ICON_DIR}/wifi.png;/usr/local/bin/tv-wifi
Entry5=Audio & UI;${ICON_DIR}/settings.png;/usr/local/bin/tv-av-settings
Entry6=Quick Controls;${ICON_DIR}/settings.png;/usr/local/bin/tv-overlay.py --toggle
Entry7=Updates;${ICON_DIR}/settings.png;/usr/local/bin/tv-updates
Entry8=Reboot;${ICON_DIR}/reboot.png;sudo /usr/bin/systemctl reboot
Entry10=Power Off;${ICON_DIR}/power.png;sudo /usr/bin/systemctl poweroff
Entry11=Back;${ICON_DIR}/back.png;:back
EOF

cat > /etc/sudoers.d/tv-power << EOF
${TARGET_USER} ALL=(ALL) NOPASSWD: /usr/bin/systemctl reboot, /usr/bin/systemctl poweroff, /usr/bin/systemctl restart getty@tty1, /bin/systemctl reboot, /bin/systemctl poweroff, /bin/systemctl restart getty@tty1, /usr/local/sbin/tv-wifi-apply, /usr/sbin/iw, /usr/sbin/rfkill, /usr/sbin/ip
EOF
chmod 440 /etc/sudoers.d/tv-power
