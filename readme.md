# Raspberry Pi / DietPi TV setup

This repository contains a modular provisioning project for a fullscreen TV
client built around Flex Launcher. The source entry point `installer.sh` loads
the ordered phase scripts in `modules/`. `build-installer.sh` creates the
standalone `dist/install.sh` bundle for GitHub release assets; generated bundles
are not tracked in the source tree. The setup configures Jellyfin and YouTube
launchers, X11, Wi-Fi and audio controls, HDMI-CEC remote input, system
information, and optional Nanoleaf ambient lighting.

## Features

- **Options → Apps** is a remote-friendly app store for choosing and installing
  supported clients and receivers. It offers Fladder for Jellyfin, Chromium for
  YouTube, LiMusic Desktop through an unofficial community ARM64 Snap, and an
  optional Bluetooth A2DP receiver for generic phone audio. LiMusic
  requires `snapd` and working strict AppArmor confinement; it has not yet been
  validated on every supported DietPi image.
- Install requires an explicit confirmation and administrator authorization
  through the graphical askpass dialog when needed. No passwordless app-install
  sudo rule is added. This first version installs apps but does not remove them.
- Installed Fladder appears as the **Jellyfin** tile. Installed Chromium or
  VacuumTube appears as the **YouTube** tile; the launcher prefers VacuumTube
  when available. Installed LiMusic Desktop appears as a **LiMusic** tile. Link
  the Android app to the Pi's desktop player to control playback; the Pi plays
  its own audio. This is not generic phone-audio casting. Listen Together's sync
  relay carries playback state, not audio. Bluetooth Audio uses BlueZ and
  PipeWire; open its **Bluetooth Audio** tile and use Bluetooth Manager to pair
  your phone. The Pi is not made permanently discoverable. Setup updates preserve
  installed apps and do not install apps the user did not select.
- Setup removes the retired Jellyfin Desktop, Kodi, and Jellium clients and their
  launchers while preserving shared dependencies and per-user app data.
- X11/Openbox/Picom and PipeWire/WirePlumber, targeting 1920×1080.
- Fullscreen screens for Nanoleaf, system information, Wi-Fi, and audio.
  Nanoleaf mirror mode can optionally suppress LEDs mapped to persistent black
  top/bottom letterbox bars; this is disabled by default.
- A remote-friendly audio mixer for master volume, stereo balance, left/right
  levels, output-device switching, mute, and stereo testing. Bass/low and
  treble/high controls appear when the audio hardware exposes ALSA mixer controls.
- HDMI-CEC remote mapping with a Green-button in-app overlay for quick volume,
  Nanoleaf, zoom, a full on-screen keyboard, detailed audio settings, app controls,
  and read-only CPU/RAM/SoC telemetry.
- Flex Options → Updates checks stable/pre-release availability and can apply a
  selected update after explicit confirmation and sudo authorization.

For a standard, non-portable VacuumTube profile, the launcher enables
SponsorBlock only when the setting is absent and the config files are
unambiguous. Existing values—including `false`—are preserved; established
profiles often already contain VacuumTube's saved default `false`, so they stay
opted out. The Chromium fallback is not integrated. SponsorBlock requires a
VacuumTube version with support (v1.4.0 or later); setup does not upgrade an
already-installed VacuumTube copy, and portable profiles are not handled. When
enabled, VacuumTube contacts the external SponsorBlock service for segment data
associated with YouTube video IDs.

The overlay works in the X11 session while Fladder or YouTube remains running.
Use the remote's Green button or Options → Quick Controls to open it; the
on-screen keyboard types into the text field that was active before opening.
A separate read-only line shows aggregate CPU usage, RAM used/total, and SoC
temperature, refreshed every 10 seconds; unavailable readings appear as `N/A`.
Nanoleaf's optional letterbox detection is in Options → Nanoleaf LEDs → Capture
& Zones. It suppresses only LEDs mapped to paired near-black top/bottom bands
after eight stable frames; existing temporal smoothing can make the change fade
gradually. Very dim scenes may not qualify, and dark UI regions or overlays can
still cause false positives. The detector is disabled by default and never
changes the global brightness or USB power limit.

The audio mixer discovers common ALSA `Bass`/`Low` and `Treble`/`High` mixer
controls; tone adjustment is unavailable when the active hardware does not expose
those controls. Stereo balance adjusts the left and right output channels together
with master volume, and the output selector also moves active audio streams when
possible. The on-screen keyboard is available from Quick Controls; focus a text
field in the active app before opening it. The Back button returns from Flex
Launcher submenus. If Green does nothing, test Options → Quick Controls and
check `/tmp/dietpi-tv-overlay.log` for CEC color-key and overlay startup events.

See [`design.md`](design.md) for the installation phases, implementation
details, assumptions, and system changes.

## Usage

For an install from a source checkout, run `sudo bash ./installer.sh` (it uses
the neighboring `modules/` directory). For the single-file install, download
`install.sh` from the GitHub Releases page and run it. The standalone release
commands are:

```sh
sudo bash ./install.sh
sudo bash ./install.sh --non-interactive
sudo bash ./install.sh --diagnose
bash ./install.sh --version
bash ./install.sh --check-update
sudo bash ./install.sh --update
sudo bash ./install.sh --update-nightly
bash ./install.sh --check-update --pre-release
sudo bash ./install.sh --update --pre-release
```

Installation requires root and modifies the host. Media clients and Bluetooth
Audio are optional: use Flex Options → Apps to select and install Fladder,
Chromium for YouTube, LiMusic Desktop, and/or Bluetooth Audio after setup.
Bluetooth Audio installs BlueZ, PipeWire's Bluetooth plugin, and Blueman; restart
the TV session once after installation so WirePlumber loads the plugin (Options
→ Audio & UI → Restart TV session). Then open its launcher and use Bluetooth
Manager to pair the phone. Enable discoverability
only while pairing; the setup does not leave it permanently enabled. The opted-in
BlueZ service remains enabled at boot, and previously paired phones may reconnect.
Bluetooth A2DP is intended to receive system audio from compatible Android and
iOS devices; pairing, routing to the TV output, and reconnect behavior still
need target testing. Latency may make it unsuitable for video lip-sync. See the
[WirePlumber Bluetooth documentation](https://pipewire.pages.freedesktop.org/wireplumber/daemon/configuration/bluetooth.html). LiMusic uses an unofficial community ARM64 Snap; installing it
may add `snapd` and enable `snapd.socket`. The install is refused unless Snap
reports strict AppArmor confinement. DietPi/kernel/AppArmor support and actual
playback should be validated on the target Pi. If `snapd` was just installed
and confinement is not ready, reboot and retry. The app store requires existing
sudo authorization for the TV account when prompted; it adds no passwordless
install rule. It does not yet remove apps. Setup removes the
retired Jellyfin Desktop Flatpak, Kodi packages, Jellium files/installer, and
their launchers, while leaving shared apt dependencies and per-user app data
untouched.
`--non-interactive` uses defaults but still performs the full installation; it
is not a dry run.
`--diagnose` collects system details into
`/tmp/dietpi-tv-diagnostic.txt`. `--version` prints this installer's
version. `--check-update` checks the latest GitHub release, and `--update`
downloads and runs its standalone installer (the full provisioning process,
not a package-only update). Add `--non-interactive` to `--update` to skip
prompts. Pre-releases are opt-in with `--pre-release`; use
`--update-nightly` to directly install the rolling nightly build. Add
`--non-interactive` to that command to skip prompts. Ordinary updates remain on
the stable channel. Source checkouts need `TV_SETUP_GITHUB_REPOSITORY=OWNER/REPO`
for update commands unless an `origin` remote can be detected. Flex Options →
Updates checks the selected channel first, then offers an explicit Apply action.
Apply uses `sudo -A` and a graphical password dialog with a remote-navigable
on-screen keyboard when sudo requests credentials; a cached sudo ticket may mean
no dialog appears. The active TV
account must already be authorized to run the command through sudo. No
passwordless updater sudo rule is installed. The UI invokes the existing
checksum-verifying updater, which re-checks the release before downloading and
running the full provisioning installer. It refuses releases that do not include
the session-preserving update capability. The active TV account is preserved,
existing TTY1 autostart settings are left unchanged, and the operation cannot be
safely canceled once started. Keep the device powered on. If sudo authorization
is unavailable or the selected release is too old for this mode, use the
interactive administrator CLI update flow instead.

## Platform assumptions

The implementation targets Debian/DietPi on ARM64 Raspberry Pi hardware,
with systemd, `apt-get`, X11 on `:0`, a `wlan0` interface, and a display
supporting 1920×1080. Nanoleaf support expects USB HID device `37FA:8202`.
The Wi-Fi regulatory country is currently set to `AT`; review this for your
location before installation.

## Validation and safety

Run the syntax-only checks before making changes:

```sh
bash -n installer.sh
bash -n build-installer.sh
./build-installer.sh
bash -n dist/install.sh
TV_SETUP_GITHUB_REPOSITORY=OWNER/REPO ./build-installer.sh dist/install.sh
bash -n dist/install.sh
```

Run `python3 -m unittest discover -s tests -v` for synthetic Nanoleaf, overlay,
update-screen, and updater-argument checks (the Nanoleaf tests require NumPy).
These tests do not replace hardware validation.

Git tags are the stable-release version source; there is no separate stable
version file. Commit and push the source changes, then tag the commit you want to
release. Pushing a `v...` tag publishes a stable release (or a prerelease for a
suffixed tag):

```sh
git tag v0.2.0
git push origin v0.2.0
```

Use a suffixed tag such as `v0.2.0-rc1` for a tagged prerelease. The GitHub
Actions workflow builds the standalone installer with the tag's version and
publishes it with a SHA-256 checksum. The updater verifies the checksum before
running a downloaded release. Pre-releases are opt-in with `--pre-release`.

The `Update nightly release` workflow runs on every push to `master`, daily, and
on manual dispatch. It maintains one prerelease at the fixed `nightly` tag,
retargets it to the latest default-branch commit, and replaces its installer and
checksum assets and build notes. Nightly versions are unique per workflow run;
`--pre-release` checks and updates prefer this rolling nightly. The local build
script uses the nearest Git tag (or `0.0.0-dev` if none exists) and inlines the
modules in source phase order.

Fladder (`nl.jknaapen.fladder`) is offered as a system ARM64 Flatpak from
Flathub in Flex Options → Apps. Once installed, the **Jellyfin** launcher tile
runs it directly. Chromium is likewise optional in the app store and provides
the **YouTube** tile; the launcher prefers an existing VacuumTube installation
and otherwise runs Chromium in TV mode. LiMusic Desktop is offered as an
unofficial community-maintained ARM64 Snap, not an upstream Linux ARM64 release.
Bluetooth Audio is an optional A2DP receiver: open the Bluetooth Audio launcher
and Bluetooth Manager, then pair the phone (make the Pi discoverable only during
pairing). It can receive general phone audio, unlike Google Cast, which only
works with compatible sender apps.
The Android app can link to and control the desktop player on the Pi; the Pi
plays the audio. This is not generic phone-audio casting. Listen Together relays
playback state, not audio. LiMusic
requires `snapd` and strict AppArmor confinement, which have not yet been
validated on every supported DietPi image. App installation is restricted to
fixed catalog IDs and requires administrator authorization. The menu is
regenerated for installed apps; use the app-store Restart Flex Launcher action
to reload it. The setup uninstalls the retired Jellyfin Desktop Flatpak and
removes obsolete Kodi/Jellium packages, artifacts, and launchers without
automatically removing shared dependencies or deleting per-user data.
The CEC bridge maps the TV remote to keyboard input; remote navigation should be
tested on the target device. Playback progress is sent to
the Jellyfin server while watching, so a crash should retain the latest reported
position; an abrupt power
loss can still lose progress since the last server update.

This validates Bash syntax only; it does not execute the script or validate
embedded Python and generated configuration. The installer modifies boot,
system, and user files, can replace saved Wi-Fi settings, enables selected
privileged operations, and does not provide general rollback. Test on a
dedicated, recoverable device before using a system with important data.

Diagnostic output may include local network identifiers, addresses,
configuration, and logs. Review and redact it before sharing. Contributor
workflow and testing guidance is in [`agents.md`](agents.md).
