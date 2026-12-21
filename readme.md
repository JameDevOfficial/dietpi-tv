# Raspberry Pi / DietPi TV setup

This repository contains a modular provisioning project for a fullscreen TV
client built around Flex Launcher. The source entry point `installer.sh` loads
the ordered phase scripts in `modules/`. `build-installer.sh` creates the
standalone `dist/install.sh` bundle for GitHub release assets; generated bundles
are not tracked in the source tree. The setup configures Jellyfin and YouTube
launchers, X11, Wi-Fi and audio controls, HDMI-CEC remote input, system
information, and optional Nanoleaf ambient lighting.

## Features

- Flex Launcher’s **Test Jellyfin Clients** submenu keeps Jellyfin Desktop as
  the fallback and lists installed optional clients: Fladder, Jellium, and Kodi.
  Jellyfin Vue is also listed and opens in Chromium.
- Jellyfin Desktop, the native Qt/libmpv client, installed from Flathub and
  launched in TV/fullscreen mode.
- Optional Fladder (ARM64 Flathub) and Kodi (Debian/DietPi package) installs
  for remote-navigation testing. Kodi requires the Jellyfin add-on before it can
  connect to a Jellyfin server.
- Optional Jellium Desktop ARM64 nightly for remote-navigation testing; it is
  unofficial, downloaded only on opt-in, and verified against GitHub’s artifact
  SHA-256 before installation.
- Jellyfin Vue, a hosted experimental client at `jf-vue.pages.dev`; the Jellyfin
  server must use HTTPS.
- VacuumTube for YouTube when installed, with a Chromium fallback.
- X11/Openbox/Picom and PipeWire/WirePlumber, targeting 1920×1080.
- Fullscreen screens for Nanoleaf, system information, Wi-Fi, and audio.
- A remote-friendly audio mixer for master volume, stereo balance, left/right
  levels, output-device switching, mute, and stereo testing. Bass/low and
  treble/high controls appear when the audio hardware exposes ALSA mixer controls.
- HDMI-CEC remote mapping with a Green-button in-app overlay for quick volume,
  Nanoleaf, zoom, a full on-screen keyboard, detailed audio settings, and app controls.

The overlay works in the X11 session while a tracked Jellyfin Desktop, Fladder,
Jellium, Kodi, Jellyfin Vue, or YouTube client remains running.
Use the remote's Green button or Options → Quick Controls to open it; the
on-screen keyboard types into the text field that was active before opening.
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
sudo bash ./install.sh --version
sudo bash ./install.sh --check-update
sudo bash ./install.sh --update
sudo bash ./install.sh --update-nightly
sudo bash ./install.sh --check-update --pre-release
sudo bash ./install.sh --update --pre-release
```

Installation requires root and modifies the host. Interactive mode offers
Fladder, Kodi, and the optional Jellium Desktop ARM64 nightly, all defaulting to
no. For a non-interactive source install, opt in with any combination of
`INSTALL_FLADDER=true`, `INSTALL_KODI_CLIENT=true`, and `INSTALL_JELLIUM=true`,
for example:

```sh
sudo env INSTALL_FLADDER=true INSTALL_KODI_CLIENT=true bash ./installer.sh --non-interactive
```

Jellium is an unofficial nightly fetched from `nightly.link` (the unauthenticated
GitHub Actions artifact-download endpoint returns 401); its SHA-256 is checked
against GitHub’s public artifact metadata before installation. The AppImage
archive is about 350 MB and needs additional temporary disk space. Fladder comes
from Flathub and Kodi from the configured apt repositories. Only installed
Fladder/Jellium/Kodi clients are listed in the submenu. Jellyfin Desktop remains
available, and Jellyfin Vue is always listed. Each app keeps its own server
connection/sign-in state; the installer does not place credentials into client
profiles.

Kodi needs a one-time, remote-controllable setup before it is a Jellyfin client:
open Kodi **Settings → File manager → Add source**, enter
`https://kodi.jellyfin.org`, and name the source (for example, `Jellyfin Repo`).
Then open **Settings → Add-ons → Install from zip file**, select that source,
and install `repository.jellyfin.kodi.zip`. If prompted, enable **Unknown
sources** in Add-ons settings. Next choose **Install from repository → Jellyfin
Kodi Add-ons → Video add-ons** and install either **JellyCon** (streaming-style
browsing) or **Jellyfin for Kodi** (syncs selected libraries into Kodi’s local
library). Launch the chosen add-on and follow its server/sign-in wizard. These
steps follow the [official Jellyfin Kodi guide](https://jellyfin.org/docs/general/clients/kodi/).
Jellyfin Vue uses the hosted `https://jf-vue.pages.dev` app and requires an HTTPS
Jellyfin server; it is an experimental third-party web client, not a locally
installed app.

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
for update commands
unless an `origin` remote can be detected.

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

Jellyfin Desktop is installed as the system Flatpak `org.jellyfin.JellyfinDesktop`
from Flathub (including its ARM64 build) and remains available in the **Test
Jellyfin Clients** submenu. Fladder is an optional ARM64 Flathub app; Kodi is
optional and needs its Jellyfin add-on configured once. Jellium is an optional,
unofficial ARM64 AppImage downloaded from the public `nightly.link` artifact
mirror; the installer compares the archive’s SHA-256 with GitHub’s public
artifact digest before installing under `/opt/jellium`. The latest-successful
workflow metadata and downloadable mirror artifact can race if upstream publishes
another build during installation; the digest check fails closed in that case.
Jellyfin Vue is always offered through Chromium at `https://jf-vue.pages.dev`,
which requires HTTPS on the Jellyfin server. Use the submenu to compare clients
without removing Jellyfin Desktop. The CEC bridge maps the TV remote to keyboard
input; remote navigation depends on the selected client and should be tested on
the target device. Playback progress is sent to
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
