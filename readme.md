# Raspberry Pi / DietPi TV setup

This repository contains `install.sh`, a provisioning script for a fullscreen
TV client built around Flex Launcher. It configures Jellyfin and YouTube
launchers, X11, Wi-Fi and audio controls, HDMI-CEC remote input, system
information, and optional Nanoleaf ambient lighting.

## Features

- Flex Launcher menu with Jellyfin, YouTube, and an Options submenu.
- Fladder for Jellyfin when installed, with a Chromium browser fallback.
- VacuumTube for YouTube when installed, with a Chromium fallback.
- X11/Openbox/Picom and PipeWire/WirePlumber, targeting 1920×1080.
- Fullscreen screens for Nanoleaf, system information, Wi-Fi, and audio.
- HDMI-CEC key mapping and optional boot-to-launcher on TTY1.

See [`design.md`](design.md) for the installation phases, implementation
details, assumptions, and system changes.

## Usage

The intended commands are:

```sh
sudo bash ./install.sh
sudo bash ./install.sh --non-interactive
sudo bash ./install.sh --diagnose
```

Installation requires root and modifies the host. Interactive mode asks for a
TV-session user, Jellyfin URL, and whether to enable TTY1 autostart.
`--non-interactive` uses defaults but still performs the full installation; it
is not a dry run. `--diagnose` collects system details into
`/tmp/dietpi-tv-diagnostic.txt`.

## Platform assumptions

The implementation targets Debian/DietPi on ARM64 Raspberry Pi hardware,
with systemd, `apt-get`, X11 on `:0`, a `wlan0` interface, and a display
supporting 1920×1080. Nanoleaf support expects USB HID device `37FA:8202`.
The Wi-Fi regulatory country is currently set to `AT`; review this for your
location before installation.

## Validation and safety

Run the syntax-only check before making changes:

```sh
bash -n install.sh
```

This validates Bash syntax only; it does not execute the script or validate
embedded Python and generated configuration. The installer modifies boot,
system, and user files, can replace saved Wi-Fi settings, enables selected
privileged operations, and does not provide general rollback. Test on a
dedicated, recoverable device before using a system with important data.

Diagnostic output may include local network identifiers, addresses,
configuration, and logs. Review and redact it before sharing. Contributor
workflow and testing guidance is in [`agents.md`](agents.md).
