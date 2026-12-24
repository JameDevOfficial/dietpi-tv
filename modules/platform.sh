# --- 2. Enable Raspberry Pi KMS GPU, HDMI Audio & Onboard Wi-Fi ---
CONFIG_TXT="/boot/firmware/config.txt"
[[ -f "$CONFIG_TXT" ]] || CONFIG_TXT="/boot/config.txt"
REBOOT_NEEDED=false

if [[ -f "$CONFIG_TXT" ]]; then
    if grep -Eq '^[[:space:]]*dtoverlay=vc4-kms-v3d$' "$CONFIG_TXT" \
       && ! grep -Eq '^[[:space:]]*dtparam=audio=off' "$CONFIG_TXT" \
       && ! grep -Eq 'vc4-kms-v3d,noaudio' "$CONFIG_TXT" \
       && ! grep -Eq '^[[:space:]]*dtoverlay=disable-wifi' "$CONFIG_TXT"; then
        skip "Boot GPU overlay, HDMI audio, and Wi-Fi hardware already enabled in $CONFIG_TXT."
    else
        log "Enabling vc4-kms-v3d, HDMI audio, and Wi-Fi hardware in $CONFIG_TXT..."
        cp -n "$CONFIG_TXT" "${CONFIG_TXT}.bak" 2>/dev/null || true
        sed -i 's/^[[:space:]]*dtoverlay=vc4-fkms-v3d/#dtoverlay=vc4-fkms-v3d/' "$CONFIG_TXT"
        sed -i 's/^[[:space:]]*dtparam=audio=off/#dtparam=audio=off/' "$CONFIG_TXT"
        sed -i 's/^[[:space:]]*dtoverlay=disable-wifi/#dtoverlay=disable-wifi/' "$CONFIG_TXT"
        sed -i 's/dtoverlay=vc4-kms-v3d,noaudio/dtoverlay=vc4-kms-v3d/g' "$CONFIG_TXT"
        sed -i 's/^[[:space:]]*#[[:space:]]*dtoverlay=vc4-kms-v3d/dtoverlay=vc4-kms-v3d/' "$CONFIG_TXT"
        grep -Eq '^[[:space:]]*dtoverlay=vc4-kms-v3d' "$CONFIG_TXT" || echo "dtoverlay=vc4-kms-v3d" >> "$CONFIG_TXT"
        REBOOT_NEEDED=true
        ok "GPU, HDMI audio, and Wi-Fi overlay enabled in $CONFIG_TXT."
    fi
fi

# Capture a known-good EDID from the actual TV; each installation opts in
# because receivers, ports and supported modes can differ.
install -d /usr/local/sbin
cat > /usr/local/sbin/tv-hdmi-recovery << 'PYEOF'
#!/usr/bin/env python3
"""Use the connected TV's EDID when KMS starts before the TV wakes up."""
import argparse
import os
import shutil
import stat
import subprocess
from pathlib import Path


PORTS = ("HDMI-A-1", "HDMI-A-2")
DRM = Path("/sys/class/drm")
FIRMWARE = Path("/lib/firmware/dietpi-tv")


def valid_edid(data):
    return (len(data) >= 128 and data.startswith(b"\x00\xff\xff\xff\xff\xff\xff\x00")
            and len(data) == 128 * (1 + data[126])
            and all(sum(data[i:i+128]) % 256 == 0 for i in range(0, len(data), 128)))


def parameters(port):
    return f"video={port}:D", f"drm.edid_firmware={port}:dietpi-tv/{port}.bin"


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("action", choices=("enable", "disable"))
    parser.add_argument("port", choices=PORTS)
    args = parser.parse_args()
    if os.geteuid() != 0:
        parser.exit(1, "Run this command with sudo.\n")

    cmdline = next((p for p in (Path("/boot/firmware/cmdline.txt"), Path("/boot/cmdline.txt"))
                    if p.is_file()), None)
    if cmdline is None:
        parser.exit(1, "Raspberry Pi cmdline.txt was not found.\n")
    try:
        old = cmdline.read_text()
        if len(old.splitlines()) != 1 or not old.strip():
            raise ValueError(f"{cmdline} is not a single kernel command line.")
        managed = parameters(args.port)
        current = old.split()
        tokens = [token for token in current if token not in managed]
        if args.action == "enable":
            # Do not replace custom KMS settings. The EDID parameter accepts
            # several connector mappings in one argument; a second argument
            # could replace them, so refuse that case as well.
            if any(token.startswith((f"video={args.port}:", "drm.edid_firmware=",
                                     "drm_kms_helper.edid_firmware=")) for token in tokens):
                raise ValueError("An existing KMS display override needs to be removed or merged first.")
            candidates = [p for p in DRM.glob(f"card*-{args.port}")
                          if (p / "status").read_text().strip() == "connected"]
            if len(candidates) != 1:
                raise ValueError(f"Turn on the TV and select its input on {args.port}, then retry.")
            data = (candidates[0] / "edid").read_bytes()
            if not valid_edid(data):
                raise ValueError("The TV did not provide a complete, valid EDID.")
            FIRMWARE.mkdir(parents=True, exist_ok=True)
            (FIRMWARE / f"{args.port}.bin").write_bytes(data)
            if shutil.which("update-initramfs") and any(Path("/boot").glob("initrd.img-*")):
                subprocess.run(["update-initramfs", "-u", "-k", "all"], check=True)
            tokens.extend(managed)
        if tokens != current:
            backup = cmdline.with_suffix(".txt.pre-tv-hdmi")
            if not backup.exists():
                shutil.copyfile(cmdline, backup)
            pending = cmdline.with_suffix(".txt.tv-hdmi-new")
            pending.write_text(" ".join(tokens) + "\n")
            pending.chmod(stat.S_IMODE(cmdline.stat().st_mode))
            pending.replace(cmdline)
        print(f"HDMI recovery {args.action}d on {args.port}. Takes effect on the next boot.")
    except (OSError, ValueError, subprocess.SubprocessError) as exc:
        parser.exit(1, f"{exc}\n")


if __name__ == "__main__":
    main()
PYEOF
chmod 0755 /usr/local/sbin/tv-hdmi-recovery

if [[ -d /etc/initramfs-tools/hooks ]]; then
    cat > /etc/initramfs-tools/hooks/dietpi-tv-edid << 'EOF'
#!/bin/sh
set -e
[ "${1:-}" != prereqs ] || exit 0
for edid in /lib/firmware/dietpi-tv/HDMI-A-*.bin; do
    [ -f "$edid" ] || continue
    mkdir -p "$DESTDIR/lib/firmware/dietpi-tv"
    cp "$edid" "$DESTDIR/lib/firmware/dietpi-tv/"
done
EOF
    chmod 0755 /etc/initramfs-tools/hooks/dietpi-tv-edid
fi

if [[ "$(tr -d '\000' 2>/dev/null < /proc/device-tree/model || true)" == "Raspberry Pi 5 Model B"* ]]; then
    install -d /usr/lib/systemd/system-shutdown
    cat > /usr/lib/systemd/system-shutdown/dietpi-tv-usb-power << 'EOF'
#!/bin/sh
# Pi 5 onboard USB-A VBUS is ganged. Switching the root-hub ports at the
# final systemd shutdown stage leaves them usable throughout normal shutdown.
[ "${1:-}" = poweroff ] || exit 0
[ ! -e /etc/dietpi-tv-keep-usb-power ] || exit 0
# systemd still has a read-only root. Only cut USB when the remaining system
# files are on directly attached SD or NVMe storage.
for mount in / /usr; do
    device="$(findmnt -nro MAJ:MIN --target "$mount")" || exit 0
    case "$(readlink -f "/sys/dev/block/$device")" in
        */usb*/*) exit 0 ;;
        */mmc_host/*|*/nvme/*) ;;
        *) exit 0 ;;
    esac
done
for control in /sys/bus/usb/devices/*-0:1.0/usb*-port*/disable; do
    [ -w "$control" ] || continue
    case "$(readlink -f "$control")" in
        */platform/axi/*.usb/xhci-hcd.*/*) printf '1\n' > "$control" ;;
    esac
done
exit 0
EOF
    chmod 0755 /usr/lib/systemd/system-shutdown/dietpi-tv-usb-power
fi

# Remove legacy Broadcom ALSA overrides that break vc4-hdmi IEC958 audio routing
if [[ -f /etc/asound.conf || -f "$TARGET_HOME/.asoundrc" ]]; then
    rm -f /etc/asound.conf "$TARGET_HOME/.asoundrc"
    ok "Removed legacy ALSA config overrides so vc4-hdmi handles audio natively."
fi

