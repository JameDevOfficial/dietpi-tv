# Agent and contributor guidance

Read [`readme.md`](readme.md) and [`design.md`](design.md) before changing or
running the installer. This project provisions a full TV session through one
Bash script with embedded generated scripts and configuration files.

## Safe workflow

- Do not run the installer with root privileges on a normal development,
  personal, or production machine. Use a disposable or recoverable DietPi
  device for integration testing.
- `--non-interactive` performs the full installation; it is not a dry run.
  `--diagnose` writes local system information that may be sensitive.
- Preserve user changes and avoid committing credentials, Wi-Fi passwords,
  diagnostic reports, or machine-specific configuration.
- Make focused changes and inspect each heredoc boundary before editing.
  Quoting and delimiter changes affect which interpreter consumes the code.
- Search for consumers of generated paths before changing a script name or
  output location. The common Tk module is generated as
  `/usr/local/lib/tv_ui.py`.

## Validation

1. Run `bash -n install.sh` after Bash changes. This is syntax-only and does
   not run the installer.
2. Validate embedded Python independently. Extract the exact heredoc payload
   and run a Python compile check; Bash syntax validation does not validate
   it.
3. Validate generated systemd, XML, INI, udev, and sudoers data with native
   tools where available. Use `visudo -cf` for sudoers in an isolated test.
4. Test end-to-end changes only on a disposable, recoverable DietPi/Raspberry
   Pi device. Record system changes and recovery steps.
5. Update the README and design document when requirements, defaults,
   generated outputs, behavior, or system effects change.
6. Report which checks were run and their results. Do not infer runtime
   success from a syntax check.

## Implementation notes

- The script targets Debian/DietPi, systemd, ARM64 releases, X11, `wlan0`,
  and Raspberry Pi media hardware. These assumptions should remain explicit.
- The Wi-Fi country is currently `AT`; make it configurable if changing
  networking behavior.
- The installer writes into `/etc`, `/usr/local`, and the selected user's
  home. Many files are overwritten, and there is no general rollback.
- The Nanoleaf udev rule, Xwrapper policy, Flatpak device access, and sudoers
  allow-list have security implications. Keep permissions narrow and validate
  generated sudoers before installation.
- Remote artifacts and the root-level `mss` pip install are not pinned by a
  checksum in the script. Preserve provenance and verify downloads when
  changing dependency installation.
- Keep application launching in the generated launch wrappers, not in the
  installer orchestration. The installer should return to its caller after
  setup completes.
