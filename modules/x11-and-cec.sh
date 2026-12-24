# --- 12. Configure Openbox & X11 1080p DPI ---
mkdir -p "$TARGET_HOME/.config/openbox"
cat > "$TARGET_HOME/.config/openbox/rc.xml" << 'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<openbox_config xmlns="http://openbox.org/3.4/rc">
  <desktops>
    <number>1</number>
  </desktops>
  <keyboard>
    <keybind key="A-F4">
      <action name="Close"/>
    </keybind>
  </keyboard>
  <applications>
    <application class="*">
      <decor>no</decor>
      <focus>yes</focus>
    </application>
  </applications>
</openbox_config>
EOF

echo "Xft.dpi: 96" > "$TARGET_HOME/.Xresources"

# --- 13. Configure HDMI-CEC Remote Control Bridge ---
cat > /usr/local/bin/cec-x11-bridge.py << 'PYEOF'
#!/usr/bin/env python3
import os
import re
import subprocess
import sys
import time

sys.path.insert(0, "/usr/local/lib")

KEYMAP = {
    "00": "Return",          # Select / OK
    "01": "Up",              # Up
    "02": "Down",            # Down
    "03": "Left",            # Left
    "04": "Right",           # Right
    "71": "Tab",             # Blue -> Next focusable control
    "72": "shift+Tab",       # Red -> Previous focusable control
    "73": "OVERLAY",         # Green -> Toggle in-app control overlay
    "09": "HOME_MENU",       # Root Menu -> Close active app back to Flex Launcher
    "0a": "HOME_MENU",       # Setup Menu
    "0b": "HOME_MENU",       # Contents Menu
    "0d": "Escape",          # Exit / Back (long press -> Close active app)
    "30": "Prior",           # Channel Up -> Page Up
    "31": "Next",            # Channel Down -> Page Down
    "44": "space",           # Play
    "45": "Escape",          # Stop
    "46": "space",           # Pause
    "48": "Left",            # Rewind
    "49": "Right",           # Fast Forward
    "4b": "Next",            # Forward / Next
    "4c": "Prior",           # Backward / Prev
}

VOLUME_STEPS = {"41": 5, "42": -5, "43": None}  # None toggles mute
PULSE_VOLUME_NORMAL = 65536  # Raw PulseAudio channel level at 100%.
REPEAT_KEYS = {"01", "02", "03", "04", "30", "31", "41", "42"}
REPEAT_DELAY_MS = 350
REPEAT_INTERVAL_MS = 120
KEY_TIMEOUT_MS = 650
LONG_BACK_MS = 1200

# libCEC reports incoming traffic as ">>" and uses millisecond timestamps.
# 44 carries a UI command (and optional operands); 45 has no operands.
KEY_FRAME_RE = re.compile(
    r"^TRAFFIC:\s*\[\s*(\d+)\]\s*>>\s*([0-9a-f]{2}):"
    r"(?:44:([0-9a-f]{2})(?::[0-9a-f]{2})*|45)\s*$",
    re.IGNORECASE,
)

def get_active_window_name():
    try:
        return subprocess.check_output(
            ["xdotool", "getactivewindow", "getwindowname"],
            stderr=subprocess.DEVNULL, text=True
        ).strip().lower()
    except Exception:
        return ""

def get_overlay_window():
    try:
        windows = subprocess.check_output(
            ["xdotool", "search", "--onlyvisible", "--name", "^TV Control Overlay$"],
            stderr=subprocess.DEVNULL, text=True
        ).splitlines()
        return windows[-1] if windows else ""
    except (OSError, subprocess.CalledProcessError):
        return ""

def activate_window(window_id):
    if not window_id:
        return False
    try:
        return subprocess.run(
            ["xdotool", "windowactivate", "--sync", window_id], check=False,
            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=1
        ).returncode == 0
    except (OSError, subprocess.TimeoutExpired):
        return False

def adjust_volume(step):
    import tv_audio

    sink = tv_audio.volume_sink()
    if step is None:
        tv_audio.run("pactl", "set-sink-mute", sink, "toggle")
        return

    volume = tv_audio.run("pactl", "get-sink-volume", sink)
    channels = [int(value) for value in re.findall(r":\s*(\d+)\s*/", volume)]
    if not channels:
        return
    loudest = max(channels)
    adjustment = round(PULSE_VOLUME_NORMAL * step / 100)
    target = max(0, min(PULSE_VOLUME_NORMAL, loudest + adjustment))
    if target == loudest:
        return
    # Scale both sides by the same factor to retain the speaker balance.
    levels = [round(target * level / loudest) if loudest else target for level in channels]
    tv_audio.run("pactl", "set-sink-volume", sink, *(str(level) for level in levels))

def send_key(code):
    if code in VOLUME_STEPS:
        adjust_volume(VOLUME_STEPS[code])
        return

    key = KEYMAP.get(code)
    if int(code, 16) & 0xF0 == 0x70:
        try:
            with open("/tmp/dietpi-tv-overlay.log", "a", encoding="utf-8") as log:
                log.write(f"{time.strftime('%Y-%m-%d %H:%M:%S')} CEC color key code={code} action={key or 'unmapped'}\n")
        except OSError:
            pass
    if key is None:
        return
    if key == "OVERLAY":
        try:
            subprocess.Popen(
                ["/usr/local/bin/tv-overlay.py", "--toggle"],
                stdin=subprocess.DEVNULL,
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
                start_new_session=True,
            )
        except OSError as error:
            try:
                with open("/tmp/dietpi-tv-overlay.log", "a", encoding="utf-8") as log:
                    log.write(f"{time.strftime('%Y-%m-%d %H:%M:%S')} CEC overlay launch failed: {error}\n")
            except OSError:
                pass
    else:
        overlay_window = get_overlay_window()
        if overlay_window:
            if not activate_window(overlay_window):
                return
            if key == "HOME_MENU":
                key = "Escape"
        elif key == "HOME_MENU":
            if "flex" not in get_active_window_name():
                subprocess.run(["xdotool", "key", "Alt+F4"], check=False)
                return
        elif key == "Escape" and "flex" in get_active_window_name():
            key = "BackSpace"
        subprocess.run(["xdotool", "key", "--clearmodifiers", key], check=False)

def key_actions(lines):
    held = {}
    for line in lines:
        frame = KEY_FRAME_RE.match(line)
        if not frame:
            continue
        timestamp, address, code = frame.groups()
        now = int(timestamp)
        address = address.lower()
        last_code, started, seen, next_repeat = held.get(address, (None, now, now, now))
        # A missing release must not suppress the next tap or make a late
        # release count as long Back.
        active = last_code is not None and 0 <= now - seen < KEY_TIMEOUT_MS

        if code is None:
            held.pop(address, None)
            if active and last_code == "0d" and now - started >= LONG_BACK_MS:
                yield "09"
            continue

        code = code.lower()
        if not active or code != last_code:
            held[address] = (code, now, now, now + REPEAT_DELAY_MS)
            yield code
            continue

        repeat = code in REPEAT_KEYS and now >= next_repeat
        if repeat:
            next_repeat = now + REPEAT_INTERVAL_MS
        held[address] = (code, started, now, next_repeat)
        # Each repeat is backed by an incoming 44 frame. Silence, a release,
        # or disconnect cannot leave an action repeating or an X11 key held.
        if repeat:
            yield code


def main():
    os.environ.setdefault("DISPLAY", ":0")
    while True:
        proc = subprocess.Popen(
            ["cec-client", "-t", "p", "-d", "8"],
            stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
            text=True,
            bufsize=1,
        )
        assert proc.stdout is not None
        for code in key_actions(proc.stdout):
            send_key(code)

        proc.wait()
        time.sleep(2)

if __name__ == "__main__":
    main()
PYEOF
chmod +x /usr/local/bin/cec-x11-bridge.py
