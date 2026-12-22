# Raspberry Pi / DietPi TV setup

This repository contains a modular provisioning project for a fullscreen TV
client built around Flex Launcher. The source entry point `installer.sh` loads
the ordered phase scripts in `modules/`. `build-installer.sh` creates the
standalone `dist/install.sh` bundle for GitHub release assets; generated bundles
are not tracked in the source tree. The setup configures Jellyfin and YouTube
launchers, X11, Wi-Fi and audio controls, HDMI-CEC remote input, system
information, and optional Nanoleaf ambient lighting.

## Features

- The main **Jellyfin** tile launches Fladder directly—no client submenu.
- Fladder is installed from Flathub as the primary Jellyfin client and launched
  fullscreen using the normal X11 fullscreen state.
- Setup removes the retired Jellyfin Desktop, Kodi, and Jellium clients and their
  launchers while preserving shared dependencies and per-user app data.
- VacuumTube for YouTube when installed, with a Chromium fallback.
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

Installation requires root and modifies the host. Fladder is installed from
Flathub as the primary Jellyfin client. The setup removes the retired Jellyfin
Desktop Flatpak, Kodi packages, Jellium files/installer, and their launchers. It
leaves shared apt dependencies and per-user app data untouched.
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

Fladder (`nl.jknaapen.fladder`) is installed as a system ARM64 Flatpak from
Flathub and is the primary Jellyfin client. The single **Jellyfin** launcher tile
runs Fladder directly. Its wrapper requests the standard X11 fullscreen state
without changing display scaling. The setup uninstalls the retired Jellyfin
Desktop Flatpak and removes obsolete Kodi/Jellium packages, artifacts, and
launchers without automatically removing shared dependencies or deleting per-user data.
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
