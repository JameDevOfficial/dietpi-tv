# Agent and contributor guidance

Read [`readme.md`](readme.md), [`design.md`](design.md), and [`TODO.md`](TODO.md).
Make focused changes and preserve existing local edits. Record unfinished
hardware checks separately from implementation or host-side test results.

## Editing generated files

- `installer.sh` sources the ordered `modules/` phases. Edit source modules;
  `build-installer.sh` regenerates the ignored `dist/install.sh`.
- Check heredoc quoting and where generated payloads execute. Preserve module
  order, generated paths, and compatibility with earlier installs. Search
  consumers before moving an entry point.
- `tv_surface.Deck` handles shared TV layouts; callers own D-pad actions and
  Back behavior. `tv_ui.py` still supplies the Nanoleaf studio; the overlay's
  Nanoleaf Deck and Bluetooth media controls are separate. Keep focus
  visible and check controls with the remote at viewing distance.
- Audio, app launching, and Bluetooth playback run in the TV session. LiMusic
  builds as the non-root TV account. Keep reviewed system install operations
  and the update entry point fixed, explicitly confirmed, and authenticated
  through existing sudo authorization.
- Keep DietPi Ethernet hotplug changes scoped to `ifup@eth0`. Preserve saved
  Wi-Fi country and credentials where possible and keep diagnostic data and
  secrets out of the repository.

## Verify safely

Never run provisioning as root on a development or production workstation.
Use a recoverable DietPi device for integration testing. `--non-interactive`
runs full provisioning; `--diagnose` dumps potentially sensitive local data.

```sh
bash -n installer.sh
bash -n build-installer.sh
for module in modules/*.sh; do bash -n "$module" || exit; done
./build-installer.sh
bash -n dist/install.sh
python3 -m unittest discover -s tests -v
```

Synthetic Nanoleaf tests require NumPy. Check generated Python with its
interpreter and generated systemd, INI, udev and sudoers files with relevant
native tooling where available (e.g. `visudo -cf` in an isolated test). Report
the commands and results; syntax and synthetic tests cannot confirm CEC,
pairing, audio routing, or network fallback on actual hardware.

## Release workflow

Pushing a `v...` tag publishes a stable release, or a prerelease if the tag has a
suffix such as `-rc1`. The nightly workflow maintains the rolling `nightly`
prerelease on pushes to `master`, daily, and on demand. Stable checks do not
silently pick prereleases; prerelease users explicitly opt in, and their
channel prefers nightly. Update the user and design docs when generated
outputs, defaults, upgrade paths, or system effects change.
