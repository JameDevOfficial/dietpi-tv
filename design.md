# Design and verification

## Provisioning and session

`installer.sh` handles diagnostics, version and update commands, then runs the
root provisioning phases. It sources `modules/` in order with shared Bash
state. `build-installer.sh` inlines the same phase list into the ignored
`dist/install.sh` release bundle. Modules generate runtime Python, Bash, systemd,
X11, Openbox, sudoers, and Flex Launcher files using heredocs.

1. Select the non-root TV account (default: `dietpi` or the first regular
   account), and choose whether to enable TTY1 autostart. Resolve the home
   through the account database.
2. Configure Raspberry Pi KMS/audio/Wi-Fi and install the X11 and audio stack,
   CEC, Wi-Fi, Python/Tk/Pillow/HID, and Flatpak dependencies. Install Flex
   Launcher. Media and Bluetooth receiver apps are installed separately.
3. Generate shared UI, session audio, Nanoleaf, Wi-Fi and receiver helpers, the
   Apps and Updates screens, launch wrappers, launcher configuration, and CEC
   bridge. Install the limited system power/network sudoers rules.
4. Write the TV user's `.xinitrc`, optional TTY1 autologin, and the canonical
   installer and release metadata. The X11 session starts PipeWire,
   WirePlumber, PipeWire PulseAudio, Openbox, Picom, CEC, and Nanoleaf; it
   relaunches Flex if it exits.

The target is ARM64 Debian/DietPi with systemd, `apt-get`, Raspberry Pi graphics
and audio, a 1080p-capable display, and X11 on `:0`. CEC and Nanoleaf hardware
are optional. The installer does not fully preflight platform compatibility.

## TV interface and audio

`/usr/local/lib/tv_surface.py` exposes `Deck`, a Tk Canvas layout with one
focused row, contextual text, and a compact layout for the Green-button side
panel, which also shows the time. Runtime screens own their action and Back
behavior. Flex uses an unbranded home and imported icons while retaining the
focus colors. The restored clock and date use local system time; the OS handles
timezone and NTP without installer overrides. The Nanoleaf studio still uses the existing
`/usr/local/lib/tv_ui.py` theme and widgets. The design prioritizes
readable focus and predictable navigation from TV viewing distance; see
[Apple's remote guidance](https://developer.apple.com/design/human-interface-guidelines/remotes)
and [Android TV navigation](https://developer.android.com/design/ui/tv/guides/foundations/navigation-on-tv).

The Audio & UI wallpaper picker previews eight palettes, including Orange
Aurora, recoloring the original aurora artwork and menu accents. After confirmation, `tv_wallpaper.py` atomically
updates the `[Background]` settings in the TV user's
`~/.config/flex-launcher/config.ini`. Flex reloads
on exit from Audio & UI after a successful save.

The CEC bridge translates remote actions to X11 keys. Incoming hold frames
repeat arrows, channel/page keys and volume; actions such as OK and Green
are sent once. Back is Backspace in Flex (`:back`) and Escape elsewhere;
Home closes the active window.
The topmost side panel toggles with Green and is also available from Flex. It
provides Nanoleaf Deck, media playback metadata/controls, and app
hide/restore/restart. The top-centered Now Playing card appears only while
playback is active and the launcher is in front; it shares playback state with
the panel. A transparent, passive status row below the date shows the network
connection, connected Bluetooth, and speaker status while the launcher is in front.
Shared screen controls derive their button fills from the selected launcher palette.
Metadata comes from BlueZ and from MPRIS
players on the TV session bus. The keyboard targets the previously active window. The
Fladder and YouTube wrappers record the active app. The read-only stats sample
aggregate CPU utilization, RAM, and SoC temperature; unavailable readings
display as `N/A`.

The TV session runs `/usr/local/lib/tv_audio.py`. It exposes a stereo PipeWire
filter sink (`tv.equalizer`) with low and high shelves routed to a real output.
Bass spans −18 to +12 dB; treble remains −12 to +6 dB. An input gain stage
reserves headroom when a shelf is boosted.
The selected output and bass/treble gains are saved in the TV user's
`~/.config/flex-launcher/sound.json`. Audio & UI exposes both tone controls;
the side panel adjusts the same bass setting. The audio screen also uses `pactl` for
volume, mute, stereo channel levels/balance, and output selection. Automatic
prefers USB audio, then HDMI and analog when available. If a manual preference
disappears, the session uses an available fallback without overwriting the
preference. Check switching during playback and device reconnect on target hardware.

## Apps and pairing

The app catalog installs selected entries after confirmation and supports
hiding/restoring tiles. Its root-owned helper exposes fixed operations through
`sudo -A`, with graphical askpass when sudo needs credentials; it adds no
passwordless sudo. Removal is limited to supported items: Bluetooth Audio,
YouTube, and Fladder are hide-only. Full provisioning preserves optional apps.

- **Fladder / YouTube:** Fladder is the Flathub ARM64 system Flatpak
  `nl.jknaapen.fladder`. The wrapper requests the X11 fullscreen state without
  changing display scaling; if it cannot find the window it records visible
  windows in `/tmp/dietpi-tv-fladder.log`. Chromium comes from the configured
  Debian repositories. The YouTube wrapper prefers existing VacuumTube; its
  SponsorBlock default preserves saved values and skips malformed, symlinked,
  portable, or ambiguous profiles.
- **LiMusic:** administrator work installs build dependencies; the TV account
  builds the pinned Native `native-v2.0.0-beta.3` revision and login companion
  with locked Cargo dependencies. Source, tooling, and logs live under
  `~/.cache/tv-limusic`; installed binaries live under
  `~/.local/lib/tv-limusic`. Upstream beta.2 and beta.3 Linux packages are
  x86-64 only. The previous ARM64 Snap route was community-maintained.
  Android linking controls playback on the Pi; Listen Together relays playback
  state rather than audio.
- **Bluetooth Audio:** opt-in BlueZ and BlueALSA receive A2DP. The TV user's
  session runs `bluealsa-aplay -D pulse`, giving phone audio the same local
  playback path as other PulseAudio clients. The built-in screen uses BlueZ
  over D-Bus; a user opens a 90-second pairable/discoverable window and approves
  matching codes. Finish, cancel, expiry, and screen exit end pairing. WirePlumber
  does not take over Bluetooth endpoints when the BlueALSA receiver is enabled.
- **Phone audio:** the Bluetooth shortcut and Audio & UI open the same screen.
  Its Wi-Fi receiver runs Shairport Sync under the X11 session, with an explicit
  on/off control and playback status. ALSA's Pulse plugin routes AirPlay into
  the session's PipeWire/PulseAudio server. The session stops its receiver on
  exit; an existing system Shairport service is left alone.
- **VLC:** installed only when selected in the catalog.
- **Photos:** fullscreen slideshow from a selected local folder; removable USB
  media must already be mounted.

Full provisioning retires Jellyfin Desktop, Kodi, and Jellium launchers and
install artifacts while preserving per-user media data and shared dependencies.

## Networking

`tv-wifi` scans `wlan0` and takes passphrases from the remote keyboard or a
physical keyboard. `/usr/local/sbin/tv-wifi-apply` handles privileged connect,
reconnect, and disconnect with `wpa_supplicant` and `dhcpcd`. It receives the
passphrase on stdin and saves the supplicant config with restrictive
permissions. A oneshot service reconnects at boot. The helper uses the country
configured in `/etc/wpa_supplicant/wpa_supplicant.conf` and defaults to `AT`;
set the two-letter `country=` value for the device's location.

On DietPi hosts using the `eth0` DHCP hotplug path, the installer uses an
instance-specific `/etc/systemd/system/ifup@eth0.service.d/tv-nonblocking.conf`
with `Type=exec` so DHCP lease acquisition does not gate login.
Wi-Fi DHCP uses IPv4 metric `3003` so a usable Ethernet route has priority;
the Ethernet link-down sysctl excludes stale routes after carrier loss.
Verify boot, carrier and lease acquisition with and without a cable,
then verify route preference and Wi-Fi fallback on the target image.

The Speed Test screen runs bounded Cloudflare transfers only after the user
selects Run. A background worker posts estimates to the TV screen; Back
cancels the current transfer and skips the remaining measurements.

## Nanoleaf

The daemon reads `~/.config/nanoleaf/config.json` and mirrors sampled screen
zones to HID device `37FA:8202`. Its `nanoleaf.sock` Unix socket carries
newline-delimited JSON for status, settings, and resets; the local studio can
request a preview. The USB brightness ceiling limits load and can adapt after
write failures. Optional letterbox detection requires eight stable frames with
paired near-black top/bottom bands and visible center content. It affects
mapped zones only, leaves brightness and the power ceiling alone, and releases
after eight nonqualifying frames. Dark scenes and overlay regions may affect
detection.

## Releases and administration

Tagged builds derive their version from the `v...` tag. The publish workflow
creates `install.sh` and its SHA-256 checksum; suffixed tags such as
`v1.0.0-rc1` publish prereleases. The local builder uses the nearest tag or
`0.0.0-dev`, unless a version is supplied. The nightly workflow runs on pushes
to `master`, daily, and on demand; it retargets the fixed `nightly` tag and
replaces its release assets.
Stable uses GitHub's latest stable release endpoint and does not fall back to
nightly. Explicit `--pre-release` checks and updates select versioned GitHub
prereleases only; `--nightly` selects only the rolling `nightly` release, as
does `--update-nightly` when applying. The Updates UI exposes these as separate
opt-in **Pre-release** and **Nightly** channels.

The canonical installer is under `/usr/local/lib/dietpi-tv-setup`, with
version and repository metadata in `/usr/local/share/dietpi-tv-setup`. The
Updates screen checks the selected channel asynchronously and requires a
separate confirmation to apply. It checks ownership and permissions of the
privileged command paths and uses fixed arguments with `sudo -A`. The updater
resolves the release again at apply time and verifies the asset against the
checked tag, version, and SHA-256 checksum. If nightly changes between check
and apply, the user must check again.
For in-app apply it also checks the session-preservation capability and passes
the current account; old installers without that capability are refused.
TTY1 autostart stays as configured. There is no general rollback or safe
mid-provisioning cancel.

## System effects and verification

The installer modifies boot configuration, `/etc`, `/usr/local`, and the TV
user's home. Review the generated sudoers and the Nanoleaf udev, Flatpak, and
Xwrapper policies when changing access. The network helper atomically replaces
its saved network file and restores the previous file if the new connection
fails. Diagnostics and the install error trap collect local configuration and
logs that may need redaction.

Check `installer.sh`, `build-installer.sh` and each Bash module with `bash -n`,
build the standalone bundle, and check its syntax. Run
`python3 -m unittest discover -s tests -v` to exercise the generated payloads
covered by tests (NumPy is needed for synthetic Nanoleaf frames). Validate
other generated Python and configuration with the appropriate interpreter
or native tool; a syntactically valid bundle does not prove runtime behavior.
On a recoverable Pi, verify CEC focus and Back, Green overlay and app
interaction, audio persistence, administrator consent and session
preservation, network fallback, and opted-in app/receiver playback. See
[`TODO.md`](TODO.md) for open hardware verification.
