# Open work and history

## Hardware validation still required

- [ ] On supported ARM64 DietPi images, build the pinned LiMusic Native beta.3
  and its login companion from source as the TV user, including on a 4 GB
  device. Verify login, Android linking, and playback. The build requires
  Debian `lld` (`ld.lld`); inspect `~/.cache/tv-limusic/build.log` and its
  reported build stage when investigating failures.
- [ ] Verify phone pairing and expiry of the 90-second pairing window, A2DP
  routing and reconnect, and latency on target Raspberry Pi hardware.
- [ ] Enable TV AirPlay and verify discovery, sender audio, EQ, and disconnect
  from an actual phone. Repeat after returning to the launcher.
- [ ] Cold-boot with the TV in standby and switch to HDMI afterward; confirm
  video, HDMI audio, and CEC with the saved EDID.
- [ ] Verify CEC hold-to-repeat, focus, Back, and the Green side panel at TV viewing distance.
  Verify software bass/treble on stereo output, output switching, and gain
  persistence across session restarts. Check USB DAC unplug/replug with live
  playback, then confirm USB power and speaker behavior after a Pi 5 shutdown.
- [ ] Check launcher Now Playing visibility and Green controls with Bluetooth
  and local MPRIS on the TV, including pause and switching to another app.
- [ ] Verify wallpaper preview, confirmation, and launcher reload on settings
  exit across all eight palettes and menu accents; check the restored launcher
  clock and date against the OS.
- [ ] Boot DietPi with and without an Ethernet cable; verify login starts
  without waiting for DHCP and the preferred route changes correctly when
  Ethernet becomes available or loses carrier.
- [ ] Verify opt-in VLC playback and the confirmed Apps and Updates flows
  through the TV account on a recoverable device.

## Completed

- [x] Split provisioning into modules, keep upgrades compatible with older
  installations, and publish versioned standalone GitHub release assets.
- [x] Provide a curated, remote-friendly app catalog with explicit confirmation
  and fixed administrator operations; do not grant passwordless install access.
- [x] Offer optional LiMusic Desktop using a pinned native ARM64 source build.
- [x] Offer optional phone audio via BlueZ and BlueALSA into PipeWire, with
  built-in timed pairing.
- [x] Provide remote overlay controls for volume, persistent software tone,
  Nanoleaf, zoom, keyboard, and app hide/restart, plus read-only system stats.
- [x] Refresh the D-pad screens, Green side panel, and unbranded Flex home.
  Import icons while retaining focus colors and restore the clock and date.
- [x] Add an aurora palette picker with preview, confirmation, and launcher
  reload on settings exit; provide eight wallpaper/menu accent palettes.
- [x] Add Nanoleaf Deck, Bluetooth now-playing controls, app hide/restore and
  supported safe removal, and Photos slideshow from mounted folders.
- [x] Make Back return from Flex Launcher submenus.
- [x] Provide sudo-authorized in-app setup updates with explicit confirmation
  and separate opt-in Pre-release and Nightly channel selection.

## Historical notes

- The earliest Fladder notes recorded fullscreen, pause/resume, and Home-key
  resume-position concerns. This records previous observations, with no new
  Fladder work or validation implied.
- The original LiMusic request pointed to Native beta.2. The interim unofficial
  ARM64 Snap required strict AppArmor confinement; its DietPi installation and
  playback verification was never closed. The active ARM64 path is the native
  source build.
- Early generic Bluetooth reception used a separate Bluetooth Manager and
  PipeWire Bluetooth integration.
- Optional Nanoleaf letterbox suppression was implemented and remains off by
  default. SponsorBlock support was implemented for eligible VacuumTube
  profiles while preserving saved settings.
- The visual redesign request emphasized the Flex theme and especially the
  overlay, with remote-first guidance and rounded/layered visuals as design
  references. See [`design.md`](design.md).
