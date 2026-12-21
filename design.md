# Design and implementation analysis

## Overview

`installer.sh` is the modular, root-oriented provisioning entry point for a
Raspberry Pi / DietPi TV appliance. It configures a fullscreen X11 environment,
installs Flex Launcher and media clients, and provides Wi-Fi, audio, system
information, HDMI-CEC, and Nanoleaf controls.

Installer phases are maintained as ordered Bash modules under `modules/`;
`installer.sh` sources them while preserving shared shell state. The standalone
`install.sh` bundle is generated only for GitHub release assets at
`dist/install.sh`; it is not tracked in the source tree. `build-installer.sh`
inlines the modules in phase order. Heredocs still generate Python, shell,
systemd, X11, Openbox, sudoers, and launcher configuration files; preserve
their quoting and phase ordering when editing.

## Installation flow

The script performs these phases in source order:

1. **Startup and diagnostics** — enables strict Bash options, sets up logging
   and an error trap, handles `--diagnose`, `--non-interactive`, version, and
   update-channel flags, then requires root for installation. It removes
   legacy LiMusic files.
2. **User configuration** — selects `dietpi` or the first regular account,
   prompts for the session user and TTY1 autostart, and creates a missing target
   account. The target name is validated and its home is resolved through the
   account database. Jellyfin server setup is done in the client on first run.
3. **Raspberry Pi boot and audio** — enables KMS, HDMI audio, and Wi-Fi in
   the boot config when available; removes legacy ALSA overrides.
4. **Base packages and access** — installs X11, Openbox, Picom,
   PipeWire/WirePlumber, graphics, Python/Tk/Pillow/HID, Wi-Fi, CEC, Flatpak,
   and Chromium packages. Installs Python `mss` if absent; configures groups,
   Nanoleaf udev access, a runtime directory, and Xorg.
5. **Media applications** — installs Flex Launcher and VacuumTube, then
   installs the stable Jellyfin Desktop Flatpak from Flathub. Interactive setup
   can optionally install Fladder from Flathub, Kodi from apt, and the unofficial
   Jellium ARM64 nightly. The Jellium installer downloads through `nightly.link`
   and verifies the GitHub Actions artifact digest.
6. **Shared UI and Nanoleaf** — writes `/usr/local/lib/tv_ui.py`, the common
   Tk widget/theme module, then writes the Nanoleaf daemon and its fullscreen
   control screen.
7. **Wi-Fi and Options screens** — writes the Wi-Fi helper and systemd
   reconnect service, plus fullscreen screens for system information, Wi-Fi,
   and audio/display controls.
8. **Launchers and Flex configuration** — writes media-client wrappers, the
   in-app control overlay, icons, the themed launcher menu, and a sudoers
   allow-list for selected power and network operations.
9. **X11, CEC, and autostart** — configures Openbox and DPI, writes the CEC
   bridge and `.xinitrc`, optionally configures TTY1 autologin, fixes target
   home ownership, and prints restart/reboot guidance.

## Components

### Diagnostics and error handling

- Logs go to `/var/log/dietpi-tv-setup.log`; the installer truncates this log
  at the beginning of an installation.
- The `ERR` trap records the failing command and line, collects diagnostics,
  and exits with the triggering status.
- `--diagnose` writes `/tmp/dietpi-tv-diagnostic.txt` and prints the report.
  It gathers device, OS, audio, network, X11, launcher, package, Flatpak, and
  process information.
- The report can contain IP and MAC addresses, SSIDs, configuration data,
  process arguments, and logs. Review and redact it before sharing.

### Shared Tk UI

`/usr/local/lib/tv_ui.py` provides the color palette, rounded canvas drawing
helper, and `RoundedCard`, `PillBadge`, and `RoundedMeter` widgets. The Nanoleaf,
system information, Wi-Fi, and AV screens import these shared definitions.

### Nanoleaf daemon and studio

The daemon loads defaults or `~/.config/nanoleaf/config.json`. In mirror mode,
`mss` captures the X11 display, samples configured screen-edge zones, applies
color processing and smoothing, and sends HID packets to USB device
`37FA:8202`. Brightness limiting and an adaptive ceiling help limit USB power
load after write failures.

A Unix-domain socket named `nanoleaf.sock` accepts newline-delimited JSON
commands, including `get_status`, `update`, `reset_brownout`, and
`reset_defaults`. The fullscreen `tv-nanoleaf` screen controls modes, color,
LED zones, and capture settings. The daemon writes a temporary preview under
`/dev/shm` while the UI requests status.

Defaults include mirror mode, 30 FPS, a maximum brightness of 85%, and top,
right, and left LED ranges. The bottom range is disabled by default. The LED
count is derived from the largest configured index.

### Wi-Fi

`tv-wifi` scans `wlan0`, displays available networks, and accepts a passphrase
through an on-screen keyboard or physical keyboard. It calls
`/usr/local/sbin/tv-wifi-apply` through `sudo` for privileged actions.

The helper supports `connect`, `reconnect`, and `disconnect`. It uses
`wpa_supplicant`, `dhcpcd`, `iw`, `rfkill`, and `ip`; a systemd oneshot service
attempts reconnection at boot. The Wi-Fi country is currently set to `AT`.

### TV session, applications, and remote

The X11 session starts PipeWire, WirePlumber, Openbox, Picom, the CEC bridge,
and Nanoleaf daemon. It attempts a 1920×1080 display mode and loops Flex
Launcher if it exits.

Flex Launcher’s **Test Jellyfin Clients** submenu always includes Jellyfin
Desktop and hosted Jellyfin Vue, and conditionally lists Fladder, Kodi, and
Jellium only when each was detected as installed. `launch-jellyfin` runs the
system Flatpak `org.jellyfin.JellyfinDesktop` with `--tv --fullscreen`; connect
to the server in the app on first launch. Fladder is the optional ARM64 Flathub
app. Kodi is installed from the configured apt repositories and requires a
one-time Jellyfin add-on setup: use Kodi’s Settings → File manager → Add source
with `https://kodi.jellyfin.org`, then install `repository.jellyfin.kodi.zip`
from that source in Add-ons → Install from zip file. Install JellyCon for
streaming-style browsing or Jellyfin for Kodi to sync selected libraries; see
the [official guide](https://jellyfin.org/docs/general/clients/kodi/).

Jellium Desktop is an unofficial ARM64 nightly, downloaded only after explicit
opt-in during interactive setup (or `INSTALL_JELLIUM=true`). The installer gets
the latest successful run’s public digest from GitHub metadata and downloads
the artifact ZIP from `nightly.link` (the unauthenticated GitHub Actions artifact
ZIP endpoint returns HTTP 401). It verifies the downloaded ZIP against the
published SHA-256 before installing under `/opt/jellium`. If a new upstream
build lands between metadata lookup and download, the digest check safely fails
and setup leaves the previous client intact. The archive is about 350 MB and
requires additional temporary disk space. Jellium uses AppImage
extract-and-run to avoid requiring FUSE and is forced fullscreen by the X11
window manager.

Jellyfin Vue is always offered through Chromium at `https://jf-vue.pages.dev`.
It is a hosted experimental client and requires an HTTPS Jellyfin server; it is
not installed locally.
The CEC bridge translates remote key codes into X11 key events through
`xdotool` (directions, select, back, playback, and Tab/Shift+Tab on Blue/Red).
The Home command sends Alt+F4 to close the active app. Jellyfin Desktop reports
playback progress to the server while playing, but a sudden power loss can lose
progress since its last server report. TV-mode remote behavior depends on the
selected client and needs testing on the actual display and remote.
`launch-jellyfin-vue` opens the hosted Vue app in its own Chromium profile;
server URLs must use HTTPS. `launch-youtube` prefers VacuumTube and falls back
to Chromium kiosk mode. All media wrappers record the running app so the overlay
can close and restart only the selected client. The Green CEC key toggles a compact topmost Tk panel;
it is also available from Options → Quick Controls. Its keyboard navigates by
arrows/OK and types into the previously active app window. It controls PipeWire
volume/mute, Nanoleaf brightness and off/mirror mode, browser zoom shortcuts,
app minimize, clean app restart, and opens the detailed audio mixer. The
on-screen keyboard is most reliable after focusing a text field and may need to
be checked per app.
The Flex `[Hotkeys]` Backspace mapping invokes `:back` in submenus; the CEC Back
key sends Backspace while Flex is active and Escape elsewhere.

The AV screen controls PipeWire sinks using `pactl`: master volume, left/right
stereo balance and channel levels, mute, output selection (including moving
active streams where possible), and a left/right speaker test. It discovers
common ALSA `Bass`/`Low` and `Treble`/`High` controls with `amixer`; tone controls
are shown as unavailable when the active hardware does not expose them. The
screen is designed for D-pad navigation: Up/Down selects a control, Left/Right
adjusts it, and OK runs actions or increases values. System Info reads
system/network details from procfs, sysfs, `ip`, `iw`, `xrandr`, and USB
enumeration.

## Inputs and assumptions

- Installation flags: `--diagnose` and `--non-interactive`; update flags:
  `--version`, `--check-update`, `--update`, `--update-nightly`, and optional
  `--pre-release`.
  Unknown arguments are ignored.
- Optional client environment flags: `INSTALL_FLADDER=true`,
  `INSTALL_KODI_CLIENT=true`, and `INSTALL_JELLIUM=true`; interactive prompts
  default to no. Kodi’s Jellyfin add-on and each client’s server credentials are
  configured separately after install.
- Noninteractive defaults: selected default account and TTY1 autostart enabled.
- Platform: Debian/DietPi with `apt-get`, `dpkg`, systemd, ARM64-compatible
  app packages, and network access to package/release repositories.
- Hardware/runtime: Raspberry Pi graphics/audio/Wi-Fi, `wlan0`, X11 on `:0`,
  a 1920×1080-capable display, and optional CEC and Nanoleaf hardware.

The script does not fully preflight OS, architecture, display mode, or
hardware compatibility. Wi-Fi country `AT` and interface names are fixed in
the implementation.

## Versioning and updates

Git tags are the release-version source; there is no separate version file to
edit or version value to synchronize. After committing source changes, pushing
a `v...` tag is the only release trigger. The workflow extracts the version
from that tag, validates its format, builds the standalone `install.sh` asset
and SHA-256 checksum, and publishes generated release notes. Tags with a
prerelease suffix are published as GitHub prereleases. The local build script
uses the nearest tag or `0.0.0-dev` when no tag is available. The updater
verifies the checksum before executing a downloaded asset. `--version` prints
the current installer version. `--check-update` queries the latest stable
GitHub release, and `--update` downloads that asset and runs the full
provisioning process. Add `--pre-release` to either update command to opt into
the latest prerelease, or use `--update-nightly` to directly select the rolling
`nightly` prerelease without an additional flag.
Installed version and repository metadata are stored under
`/usr/local/share/dietpi-tv-setup`, and the canonical installer (plus source
modules for checkout installs) under
`/usr/local/lib/dietpi-tv-setup`. The update command therefore retains the
existing installer's upgrade path for already-configured systems rather than
removing existing setup features.

## System changes and operational considerations

The script installs system packages, downloads applications, may install
Python `mss` with root pip, and writes files under `/etc`, `/usr/local`, and
the target user's home. It may edit boot config, remove ALSA overrides and
legacy LiMusic files, enable a systemd service, configure TTY1 autologin,
replace user configuration, and recursively change ownership of the target
home. Only the boot config gets an explicit backup attempt; there is no
general rollback.

Treat installation as a privileged host change. Test on a recoverable device
before using a system with important data. The Wi-Fi helper replaces saved
network configuration before confirming a new connection. The Nanoleaf udev
rules grant broad device permissions; Xwrapper and Flatpak access are also
broad. Remote application downloads and root-level pip installs are not
pinned by a checksum in this script.

## Validation

`bash -n installer.sh` and `bash -n build-installer.sh` check source syntax
without executing the installer. Build and check `dist/install.sh` with
`./build-installer.sh` (or pass an explicit output path); this also verifies
that all module includes were bundled. These checks do not validate embedded
Python, generated configuration, package availability, or runtime behavior.
Validate generated payloads separately and use a disposable DietPi/Raspberry
Pi installation for integration tests.
