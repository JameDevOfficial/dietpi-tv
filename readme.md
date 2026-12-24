# Raspberry Pi / DietPi TV setup

Turn an ARM64 Raspberry Pi running DietPi into a fullscreen TV client with
Flex Launcher, HDMI-CEC remote control, and optional media apps and Nanoleaf
ambient lighting. The session uses X11, Openbox, Picom, and PipeWire and targets
a 1920×1080 display.

## Install

From a checkout, run `sudo bash ./installer.sh`. For a single-file install,
download `install.sh` from [GitHub Releases](../../releases) and run
`sudo bash ./install.sh`. No stable release has been published yet; a source
checkout or the rolling `nightly` prerelease is available.

The installer selects a TV account and can configure TTY1 autostart.
`--non-interactive` accepts the defaults and runs full provisioning. Setup
modifies boot, system, and user files, can replace saved Wi-Fi settings, and has
no general rollback. Use a recoverable device. Set the Wi-Fi regulatory country
to the two-letter code for your location (`AT` is the fallback); see
[networking](design.md#networking).

## Using the TV

- **Flex Launcher:** the unbranded home has imported icons with the existing
  focus colors and a restored clock and date. Browse with the D-pad, select with
  OK, and use Back to return from Options. The clock and date use local system
  time; the OS manages timezone and NTP.
- **Options:** use the redesigned screens to check system information, connect
  to Wi-Fi, adjust sound, install apps, or check updates. The common layout
  highlights the focused row and shows its context; Up/Down browses, OK selects,
  and Left/Right adjusts values where shown.
- **Green / Options → Quick Controls:** open the side panel over the current app
  for volume, mute, bass, Nanoleaf Deck, zoom, keyboard, app hide/restore or
  restart, and Now Playing controls for Bluetooth and compatible local players. The
  panel shows a clock and read-only CPU, RAM, and SoC temperature. Focus a text
  field in the app before opening the on-screen keyboard.
- **Now Playing:** a compact card at the top center shows the track and artist
  while music is playing on the launcher. It hides when playback pauses or
  another app opens. The thin progress bar includes the track length when
  available. Use Green to open the larger playback controls.
- **Launcher status:** white icons below the date show Ethernet or Wi-Fi,
  connected Bluetooth, and speaker status.
- **Options → Speed Test:** select Run to estimate latency, download speed, and
  upload speed against Cloudflare. Results depend on the route and test server.
- **Options → Audio & UI:** adjust sound, choose a named output or **Automatic**,
  test stereo, or restart the TV session. Automatic prefers an available USB DAC
  and falls back to another output. A manual preference is remembered even if
  the device is unplugged. The screen also shows the active output. Bass and
  treble are software controls for stereo PipeWire audio and persist across sessions.
- **Options → Audio & UI → Wallpaper color:** preview eight palettes, including
  Orange Aurora, across the wallpaper and menu accents, then select and confirm
  one. Flex reloads when you leave Audio & UI after saving.
- **Options → Nanoleaf LEDs → Capture & Zones:** optional letterbox detection
  suppresses LEDs mapped to persistent top/bottom black bars. It is off by
  default and leaves overall brightness and the USB power limit in place.

### USB DAC power on Raspberry Pi 5

If a USB DAC buzzes after shutdown, run `sudo rpi-eeprom-config -e`, set
`POWER_OFF_ON_HALT=1`, and reboot once to apply the EEPROM change. On a Pi 5,
subsequent clean power-offs should cut power to all four onboard USB-A ports.
A DAC with a separate power supply may stay powered. The installer does not
change the EEPROM automatically.

## Optional apps

Open **Options → Apps**, select the apps you want, and confirm the install.
System dependencies use administrator authorization through the on-screen
password dialog when required; the TV account must already have sudo access.
The store installs from a fixed catalog and adds no passwordless app-install
rule. Choose **Restart Flex Launcher** after installing to see the new tiles.

| App | What it does |
| --- | --- |
| Jellyfin | Installs Fladder from Flathub for ARM64. Set the server in Fladder on first launch. |
| YouTube | Installs Chromium for TV mode. The tile prefers an existing VacuumTube install. |
| LiMusic | Builds the pinned upstream LiMusic Native `native-v2.0.0-beta.3` source as the non-root TV user. The Linux binaries published for Native beta.2 and beta.3 are x86-64 only. The Android app can control the Pi player; Listen Together relays playback state and the Pi plays its own audio. |
| Bluetooth Audio | Receives generic phone audio over A2DP using BlueZ and BlueALSA, with playback through the TV session's PipeWire PulseAudio interface. |
| VLC | Opt-in local and network media player. |
| Photos | Shows local photos in a fullscreen slideshow. Choose an already-mounted folder; mount USB drives before opening Photos. |

Apps can be hidden or restored in the catalog. Removal is limited to supported
items; Bluetooth Audio, YouTube, and Fladder are hide-only.

After installing Bluetooth Audio, restart the TV session once via
**Options → Audio & UI**. Open **Bluetooth Audio → Pair a phone**, then select
the TV in the phone's Bluetooth settings. Check the code on both screens before
accepting. The pairing window closes after 90 seconds or when you end it.
Select the TV as the phone's media output. Pairing, reconnect behavior, routing,
and latency still need target hardware validation.

VacuumTube v1.4.0 or later can use SponsorBlock. The launcher sets it only for
an unambiguous standard profile without a saved value; any existing choice,
including `false`, is preserved. When enabled, VacuumTube requests segment
data from the SponsorBlock service using YouTube video IDs.

## Updates

**Options → Updates** checks the selected channel. Stable is the default;
**Pre-release** checks versioned prereleases only, while **Nightly** checks the
rolling nightly release only. Until a stable release is published, explicitly
opt in to either test channel. Applying
an update is a separate confirmation and uses existing sudo authorization.
It verifies that the installer matches the checked release and runs full
provisioning while preserving the TV account and TTY1 autostart settings. If
nightly changes before Apply, check again. Keep the device powered on until
provisioning completes. Existing optional apps are preserved.

On the command line, from a checkout (replace `installer.sh` with `install.sh`
for a release bundle):

```sh
bash ./installer.sh --version
bash ./installer.sh --check-update
bash ./installer.sh --check-update --pre-release
sudo bash ./installer.sh --update
sudo bash ./installer.sh --update --pre-release
sudo bash ./installer.sh --update-nightly
```

`--nightly` chooses nightly for `--check-update` or `--update`; the dedicated
`--update-nightly` command applies it. Use `--non-interactive` with
an update command to accept the installer defaults. If a checkout has no
GitHub `origin`, set `TV_SETUP_GITHUB_REPOSITORY=OWNER/REPO` for the update
command. If the in-app updater rejects an older release as incompatible, use
the interactive administrator CLI update.

## Troubleshooting

- **Updates report `Could not resolve host: api.github.com`:** the device could
  not look up GitHub's address. Use `ip route show default` to check the
  gateway, look for `nameserver` entries in `/etc/resolv.conf`, and see whether
  `getent ahosts github.com` also fails. DietPi manages the Ethernet gateway and
  DNS settings under **Network Options: Adapters → Ethernet**.
- **Green does nothing:** try **Options → Quick Controls** and check
  `/tmp/dietpi-tv-overlay.log` for CEC key and startup events.
- **A phone pairs but no audio plays:** select the TV as the phone's media
  output, check the selected TV sink in **Audio & UI**, and confirm the TV
  session was restarted after installation.
- **LiMusic build fails:** check `~/.cache/tv-limusic/build.log` in the TV
  account. The log reports the stage (`checking build requirements`, Rust
  toolchain, pinned source, login companion, native player, binary checks, or
  installation); build-stage failures also print that stage and the full log
  path. LiMusic requires the Debian `lld` package (`ld.lld`). A 4 GB ARM build
  has not been verified.
- **Repair a known broken in-app Nightly verifier:** run the offline repair from
  this checkout on the installed DietPi system:
  `sudo python3 tools/repair-nightly.py`. It backs up
  `/usr/local/lib/dietpi-tv-setup/install.sh` to
  `/usr/local/lib/dietpi-tv-setup/install.sh.nightly-verifier.bak` (without
  replacing an existing backup) and only changes a recognized, safe installer
  bundle with the exact known broken verifier. It refuses unexpected layouts,
  unsafe files/directories, an active update/repair, or a mismatched existing
  backup, leaving the installer unchanged. After a successful repair, reopen
  the TV UI and retry the update.
- **Network preference:** Ethernet should win when both interfaces have a
  default route; inspect `ip route` for the active routes and metrics.
- **Provisioning fails:** check `/var/log/dietpi-tv-setup.log`. Run
  `sudo bash ./installer.sh --diagnose` (or `sudo tv-diagnose` on an installed
  system) to write `/tmp/dietpi-tv-diagnostic.txt`. Review and redact
  configuration, addresses, network names, and logs before sharing.

See [`design.md`](design.md) for implementation and verification details and
[`TODO.md`](TODO.md) for open hardware checks.
