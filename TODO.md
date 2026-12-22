# New Features and fixes for later versions

- [x] Keep Jellyfin server settings in the Jellyfin Desktop profile instead of installer config.
- [x] Add a remote-friendly app store where users select supported apps and explicitly install them; app installs use fixed admin operations and do not add passwordless sudo.
- [x] Add optional LiMusic Desktop to the app store through the unofficial community-maintained ARM64 Snap; the Android app can control the Pi player, but this is not generic phone-audio casting and the sync relay is not an audio server.
- [ ] Validate Snap installation, strict AppArmor confinement, Android linking, and LiMusic playback on supported DietPi images. This does not imply an upstream Linux ARM64 Native beta is available.
- [x] Add optional generic phone-audio streaming through Bluetooth A2DP using BlueZ and PipeWire, with an explicit Bluetooth Manager pairing step rather than permanent discoverability; guide users to restart the TV session after installing the plugin.
- [ ] Validate phone pairing, A2DP audio routing to the TV output, reconnect behavior, and latency on supported DietPi Raspberry Pi hardware.
- [x] Add an in-app remote overlay for volume, LEDs, supported bass controls, zoom, keyboard, app hide, and app restart.
- [x] Make the remote Back key return from Flex Launcher submenus.
- [x] Detect letterboxed video and adapt Nanoleaf brightness for unused screen regions (optional per-region LED suppression; disabled by default).
- [x] Add sudo-authorized in-app apply for stable/pre-release setup updates; it runs full provisioning and adds no passwordless sudo rule.
- [ ] Refactor the custom made ui to look more modern. Like a complete Modern UI with transparency effects and more rounded borders. and maybe gradients. Abandon the current design completely. Do some research before that. Maybe like apple tv. Also redo the flex ui if possible. especially the overlay ui.
- [x] Add read-only CPU, RAM, and SoC-temperature stats to the overlay.
