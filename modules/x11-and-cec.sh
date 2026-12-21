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
import time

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

PRESS_RE = re.compile(r">>\s*[0-9a-fA-F]{2}:44:([0-9a-fA-F]{2})")
RELEASE_RE = re.compile(r">>\s*[0-9a-fA-F]{2}:45")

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

def send_key(code):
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

def main():
    os.environ.setdefault("DISPLAY", ":0")
    last_key = None
    press_time = 0.0

    while True:
        proc = subprocess.Popen(
            ["cec-client", "-t", "p", "-d", "8"],
            stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
            text=True,
            bufsize=1,
        )
        assert proc.stdout is not None
        for line in proc.stdout:
            m_press = PRESS_RE.search(line)
            if m_press:
                code = m_press.group(1).lower()
                if code != last_key:
                    last_key = code
                    press_time = time.monotonic()
                    send_key(code)
                continue

            if RELEASE_RE.search(line):
                if last_key == "0d" and (time.monotonic() - press_time) >= 1.2:
                    send_key("09")
                last_key = None
                press_time = 0.0

        proc.wait()
        time.sleep(2)

if __name__ == "__main__":
    main()
PYEOF
chmod +x /usr/local/bin/cec-x11-bridge.py
