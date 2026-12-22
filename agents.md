# Agent and contributor guidance

Read [`readme.md`](readme.md) and [`design.md`](design.md) before changing or
running the installer. Provisioning phases live in `modules/`; `installer.sh`
sources them for checkout-based installs, and `build-installer.sh` generates
the standalone release bundle at `dist/install.sh`. Generated bundles are not
tracked in the source tree. Many modules still contain embedded generated
scripts and configuration files.

## Safe workflow

- Do not run the installer with root privileges on a normal development,
  personal, or production machine. Use a disposable or recoverable DietPi
  device for integration testing.
- `--non-interactive` performs the full installation; it is not a dry run.
  `--diagnose` writes local system information that may be sensitive.
- Preserve user changes and avoid committing credentials, Wi-Fi passwords,
  diagnostic reports, or machine-specific configuration.
- Stable releases are triggered by pushing a `v...` Git tag after committing
  source changes. A suffix such as `-rc1` publishes a GitHub prerelease. The
  rolling `nightly` prerelease is updated by `.github/workflows/nightly.yml` on
  pushes to `master`, daily, and by manual dispatch; device prerelease updates
  require the explicit `--pre-release` flag or the dedicated `--update-nightly`
  command.
- Make focused changes and inspect each heredoc boundary before editing.
  Quoting and delimiter changes affect which interpreter consumes the code.
- Search for consumers of generated paths before changing a script name or
  output location. The common Tk module is generated as
  `/usr/local/lib/tv_ui.py`.

## Validation

1. Run `bash -n installer.sh` and `bash -n build-installer.sh` after Bash
   changes. These are syntax-only.
2. Build the standalone bundle with `./build-installer.sh` (default output:
   ignored `dist/install.sh`; an alternate path can be passed explicitly).
   The builder derives its version from the nearest Git tag; the release
   workflow passes the pushed tag's version explicitly. Run
   `bash -n dist/install.sh` to validate the generated bundle.
3. Run `python3 -m unittest discover -s tests -v` to compile and test the
   Nanoleaf, overlay telemetry, updater-screen/askpass heredocs, and update CLI
   argument forwarding. Synthetic
   Nanoleaf frame tests require NumPy; Bash syntax validation alone does not
   validate embedded Python.
4. Validate generated systemd, XML, INI, udev, and sudoers data with native
   tools where available. Use `visudo -cf` for sudoers in an isolated test.
5. Test end-to-end changes only on a disposable, recoverable DietPi/Raspberry
   Pi device. Record system changes and recovery steps.
6. Update the README and design document when requirements, defaults,
   generated outputs, behavior, or system effects change.
7. Report which checks were run and their results. Do not infer runtime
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
