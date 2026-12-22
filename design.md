# Design and implementation analysis

## Overview

`installer.sh` is the modular, root-oriented provisioning entry point for a
Raspberry Pi / DietPi TV appliance. It configures a fullscreen X11 environment,
installs Flex Launcher and offers optional media clients through the app store,
and provides Wi-Fi, audio, system information, HDMI-CEC, and Nanoleaf controls.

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
   PipeWire/WirePlumber, graphics, Python/Tk/Pillow/HID, Wi-Fi, CEC, and
   Flatpak. Media clients are not base dependencies. Installs Python `mss` if
   absent; configures groups, Nanoleaf udev access, a runtime directory, and Xorg.
5. **Launcher and app store** — installs Flex Launcher and the remote-friendly
   app store. Fladder (Flathub), Chromium (Debian packages), LiMusic Desktop
   (unofficial community ARM64 Snap), and Bluetooth Audio (BlueZ + PipeWire
   Bluetooth + Blueman) are optional and installed only after explicit selection
   and confirmation. LiMusic may install `snapd` and requires strict AppArmor
   confinement. Bluetooth Manager is launched on demand from its app tile; enable
   adapter discoverability only while pairing, as the setup does not leave it
   enabled. The YouTube wrapper still prefers an existing VacuumTube install.
   Retired Jellyfin Desktop, Kodi, and Jellium apps are removed while shared
   dependencies and per-user data are left in place.
6. **Shared UI and Nanoleaf** — writes `/usr/local/lib/tv_ui.py`, the common
   Tk widget/theme module, then writes the Nanoleaf daemon and its fullscreen
   control screen.
7. **Wi-Fi and Options screens** — writes the Wi-Fi helper and systemd
   reconnect service, plus fullscreen screens for system information, Wi-Fi,
   and audio/display controls.
8. **Launchers and Flex configuration** — writes media-client wrappers, the
   in-app control overlay, icons, the themed launcher menu, and a sudoers
   allow-list for selected power and network operations. The Apps screen uses a
   separate sudo-authenticated fixed-command helper and adds no app-install
   sudoers entry.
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

### Future UI redesign research

The visual redesign TODO spans the shared Tk screens, Flex menu, and remote
overlay; it should be treated as a staged design project rather than a single
style-only edit. TV guidance consistently prioritizes remote-first navigation,
visible focus, predictable Back behavior, large readable elements, and low
information density. An “Apple TV-like” direction should borrow those broad
principles, not copy Apple’s exact interface. For this Raspberry Pi target,
subtle layered surfaces and restrained gradients can be explored while keeping
text/focus contrast strong; avoid relying on expensive live blur until verified
on-device. Prototype the shared theme and overlay first, then check navigation
and legibility from viewing distance on the target display.

Research references:

- [Apple Human Interface Guidelines: Remotes](https://developer.apple.com/design/human-interface-guidelines/remotes)
- [Android TV: Navigation on TV](https://developer.android.com/design/ui/tv/guides/foundations/navigation-on-tv)
- [Android TV: Layouts](https://developer.android.com/design/ui/tv/guides/styles/layouts)
- [Samsung Smart TV: Design Principles](https://developer.samsung.com/smarttv/design/design-principles.html)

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
count is derived from the largest configured index. Optional letterbox detection
is disabled by default; when enabled it requires eight frames with paired
near-black top/bottom bands whose measured heights stay close to the first
candidate, plus visible center content. It suppresses only the LED samples mapped
to those unused screen regions; the existing color smoothing can make the change
fade gradually. Detection releases after eight consecutive frames with no
qualifying candidate and does not modify global brightness or the USB power
ceiling. It is a local image heuristic, not video-player metadata. Very dim
content may not qualify, while dark UI regions and overlays can still cause
false positives.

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

The main menu’s **Jellyfin** tile launches Fladder directly when installed.
Fladder (`nl.jknaapen.fladder`) is offered through Options → Apps as a system
ARM64 Flatpak. The main menu’s **YouTube** tile appears when Chromium or
VacuumTube is installed; its wrapper prefers VacuumTube and falls back to
Chromium. The store installs Chromium from the configured Debian repositories. When
LiMusic is installed, a **LiMusic** tile launches its desktop player; its Android
app can link to and control the Pi player. The Fladder wrapper searches for its
window by class or title, then requests the
standard X11 fullscreen state twice around startup to handle delayed window
creation. It does not alter display resolution or apply scaling/effects. If no
Fladder window is found, it records the visible window list in
`/tmp/dietpi-tv-fladder.log`.

The setup uninstalls the retired Jellyfin Desktop Flatpak, removes Kodi packages
(`kodi`, `kodi-bin`, `kodi-data`) and the Jellium AppImage/installer, and removes
their launch scripts. It does not autoremove shared dependencies or delete
per-user application data.
The CEC bridge translates remote key codes into X11 key events through
`xdotool` (directions, select, back, playback, and Tab/Shift+Tab on Blue/Red).
The Home command sends Alt+F4 to close the active app. Fladder’s TV-mode remote
behavior should be tested on the actual display and remote.
`launch-youtube` prefers VacuumTube and falls back to Chromium kiosk mode. Before
launching VacuumTube, it runs a best-effort helper that enables the `sponsorblock`
setting only when the standard, non-portable XDG config (or a lone legacy
`state.json`) has no such key. Saved settings are preserved, including `false`;
malformed files, symlinked config files, and profiles with both current and
legacy files are left unchanged because installed VacuumTube versions can differ
in their migration behavior. The setup does not upgrade an already-installed
VacuumTube copy, so versions predating SponsorBlock support may ignore the
setting. Portable profiles are not detected. This setting does not affect the
Chromium fallback. When enabled, VacuumTube queries the external SponsorBlock
service for segment information associated with YouTube video IDs.

The Fladder and YouTube wrappers record the running app so the overlay can close and
restart only the selected client. The Green CEC key toggles a compact topmost Tk panel;
it is also available from Options → Quick Controls. Its keyboard navigates by
arrows/OK and types into the previously active app window. It controls PipeWire
volume/mute, Nanoleaf brightness and off/mirror mode, browser zoom shortcuts,
app minimize, clean app restart, and opens the detailed audio mixer. The
on-screen keyboard is most reliable after focusing a text field and may need to
be checked per app. A separate read-only overlay line reports aggregate CPU
utilization, RAM used/total, and SoC temperature from procfs/thermal sysfs every
10 seconds; unavailable readings display as `N/A`. CPU percentage uses the change
in aggregate `/proc/stat` counters since the previous poll.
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

The runtime app store installs Fladder from Flathub, Chromium from the
configured Debian repositories, LiMusic Desktop from an unofficial,
community-maintained ARM64 Snap, or Bluetooth Audio support, only after the user
selects apps and confirms.
LiMusic installation may install `snapd` and enable `snapd.socket`; it proceeds
only when `snap debug confinement` reports `strict`. Snap/AppArmor support and
playback still require validation on supported DietPi images. Bluetooth Audio
installs BlueZ, WirePlumber's PipeWire Bluetooth plugin, and Blueman for pairing;
Bluetooth A2DP can receive general phone audio, unlike app-specific Google Cast.
The adapter is not made permanently discoverable. Bluetooth routing and latency
still need validation on target hardware. The Android app
can link to and control the desktop player on the Pi, which plays the audio;
this is not generic phone-audio casting. Listen Together's sync relay carries
playback state, not audio. The store uses
`sudo -A` with the existing graphical askpass helper and fixed catalog IDs; it
does not grant passwordless package-manager access. The first version is
install-only, does not autoremove packages, and does not expose arbitrary URLs or
package names. Existing app installs are preserved by full provisioning
updates. This community package is distinct from an upstream Linux ARM64 Native
release.

## Inputs and assumptions

- Installation flags: `--diagnose` and `--non-interactive`; update flags:
  `--version`, `--check-update`, `--update`, `--update-nightly`, and optional
  `--pre-release`.
  Unknown arguments are ignored.
- Fladder is the default Jellyfin client. Connect to the Jellyfin server in
  Fladder on first launch.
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
removing existing setup features. Flex Options → Updates runs the existing
read-only `--check-update` and `--check-update --pre-release` paths asynchronously.
After a successful check for the selected channel, the user can explicitly
confirm an apply. The apply task runs the existing `--update` path through
`sudo -A` with a generated Tk askpass dialog and remote-navigable keyboard when
sudo requests credentials; an authenticated sudo ticket may avoid another prompt. No passwordless sudoers
entry is added. Before privilege escalation, it requires the canonical installer, askpass
program, `sudo`, and every parent directory to be root-owned and not group/world
writable. It uses a fixed argument vector, and the canonical updater still
verifies the release checksum before running the downloaded full provisioner.

The apply path passes the active non-root TV account to the downloaded installer
and uses a dedicated non-interactive mode that selects that existing account
without creating one. Before execution, the current updater checks a capability
marker in the checksummed download; releases without the session-preservation
mode are refused, avoiding accidental fallback to older `--non-interactive`
defaults. That mode leaves existing TTY1 autostart configuration untouched
instead of applying the ordinary non-interactive default. Sudo must already
authorize the account; otherwise the operation fails without a wider privilege
grant. The screen requires a second confirmation, shows installer
output, and does not expose a cancel action because interrupting provisioning
can leave the system partially configured. Release metadata is fetched again at
apply time, so a mutable pre-release/nightly may differ from the earlier check.

## System changes and operational considerations

The setup installs base system packages, may install Python `mss` with root
pip, and writes files under `/etc`, `/usr/local`, and
the target user's home. It may edit boot config, remove ALSA overrides and
legacy LiMusic files, install optional `snapd` and enable its socket when the
user requests LiMusic, or install BlueZ and enable its system service when the
user requests Bluetooth Audio. Bluetooth discoverability is not enabled by
setup. The setup may also configure TTY1 autologin during
ordinary installs, replace user configuration, and recursively change
ownership of the target home. In-app updates deliberately leave TTY1 autologin
configuration unchanged but still run the full provisioning process. Only the
boot config gets an explicit backup attempt; there is no general rollback.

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
