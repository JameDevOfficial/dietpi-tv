#!/usr/bin/env python3
"""Offline repair for the known broken in-app Nightly verifier."""

import argparse
import fcntl
import os
from pathlib import Path
import re
import stat
import subprocess
import tempfile


INSTALLER = Path("/usr/local/lib/dietpi-tv-setup/install.sh")
BACKUP_SUFFIX = ".nightly-verifier.bak"
SAFE_OPEN = os.O_NOFOLLOW | os.O_NONBLOCK

# Match the standalone layout produced by build-installer.sh.
BUNDLE_HEADER = re.compile(rb"""#!/usr/bin/env bash
set -Eeuo pipefail

SCRIPT_PATH="\$\(realpath "\$0"\)"
PROJECT_DIR="\$\(cd -- "\$\(dirname -- "\$\{BASH_SOURCE\[0\]\}"\)" && pwd\)"
MODULE_DIR="\$PROJECT_DIR/modules"
GITHUB_REPOSITORY="\$\{TV_SETUP_GITHUB_REPOSITORY:-(?:[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+)?\}"
INSTALLER_HOME="/usr/local/lib/dietpi-tv-setup"
VERSION_DIR="/usr/local/share/dietpi-tv-setup"
INSTALLER_VERSION="[0-9]+\.[0-9]+\.[0-9]+(?:[.-][0-9A-Za-z.-]+)?"
LOG_FILE="/var/log/dietpi-tv-setup.log"
""")

# Exact verifier framing from d989d41 and Nightly 0.0.0-nightly.15.1.
VERIFIER_PREFIX = rb'''verify_update_payload() {
    local installer="$1" checksum_file="$2" expected_checksum actual_checksum
    expected_checksum=$(awk 'NR == 1 { print $1 }' "$checksum_file")
    actual_checksum=$(sha256sum "$installer" | awk '{ print $1 }')
    if [[ ! "$expected_checksum" =~ ^[[:xdigit:]]{64}$ || "$expected_checksum" != "$actual_checksum" ]]; then
        err "Checksum verification failed for release ${LATEST_TAG}."
        return 1
    fi
    if [[ -n "${CHECKED_CHECKSUM:-}" && "$actual_checksum" != "$CHECKED_CHECKSUM" ]]; then
        err "The checked installer has changed. Check the channel again before applying."
        return 1
    fi
'''
BROKEN_VERSION_CHECK = rb'''    if [[ -n "${CHECKED_VERSION:-}" ]] && ! awk -v version="$CHECKED_VERSION" '
        $0 == "# BEGIN BUILT VERSION" {
            if (getline && $0 == "INSTALLER_VERSION=\"" version "\"" &&
                getline && $0 == "# END BUILT VERSION") found = 1
            exit
        }
        END { exit !found }
'''
VERIFIER_SUFFIX = rb'''    ' "$installer"; then
        err "The downloaded installer does not match the checked version. Check the channel again before applying."
        return 1
    fi
    if [[ "$IN_APP_UPDATE" == "true" ]] \
       && ! download_supports_session_preserving_update "$installer"; then
        err "Release ${LATEST_VERSION} does not support session-preserving in-app updates. Use the interactive CLI update from an administrator terminal."
        return 1
    fi
}
'''

FIXED_VERSION_CHECK = rb'''    # build-installer.sh replaces the marked source block with one literal assignment.
    # Stop at the end of the version header so bundled code cannot stand in for it.
    if [[ -n "${CHECKED_VERSION:-}" ]] && ! awk -v version="$CHECKED_VERSION" '
        /^INSTALLER_VERSION=/ {
            count++
            matches = ($0 == "INSTALLER_VERSION=\"" version "\"")
        }
        /^LOG_FILE=/ {
            header_end = 1
            exit
        }
        END { exit !(header_end && count == 1 && matches) }
'''
BROKEN_VERIFIER = VERIFIER_PREFIX + BROKEN_VERSION_CHECK + VERIFIER_SUFFIX
FIXED_VERIFIER = VERIFIER_PREFIX + FIXED_VERSION_CHECK + VERIFIER_SUFFIX


def trusted_file(fd, *, single_link=True):
    metadata = os.fstat(fd)
    if (
        not stat.S_ISREG(metadata.st_mode)
        or metadata.st_uid != os.geteuid()
        or metadata.st_mode & 0o7022
        or (single_link and metadata.st_nlink != 1)
    ):
        raise ValueError("Unexpected file type, ownership, permissions, or link count")
    return metadata


def save_backup(backup, temporary, original):
    backup_copy = temporary / backup.name
    with os.fdopen(os.open(backup_copy, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600), "wb") as saved:
        os.fchmod(saved.fileno(), 0o600)
        saved.write(original)
        saved.flush()
        os.fsync(saved.fileno())
    try:
        os.link(backup_copy, backup)
    except FileExistsError:
        # A previous repair may have stopped after creating the backup.
        with os.fdopen(os.open(backup, os.O_RDONLY | SAFE_OPEN), "rb") as saved:
            metadata = trusted_file(saved.fileno(), single_link=False)
            if stat.S_IMODE(metadata.st_mode) != 0o600 or saved.read() != original:
                raise ValueError(f"Existing backup does not match: {backup}") from None
    backup_copy.unlink()


def repair(installer):
    """Repair a bundle under an already trusted parent directory."""
    directory = installer.parent
    backup = installer.with_name(installer.name + BACKUP_SUFFIX)
    lock_fd = os.open(directory / ".update.lock", os.O_RDWR | os.O_CREAT | SAFE_OPEN, 0o600)
    try:
        trusted_file(lock_fd)
        try:
            fcntl.flock(lock_fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError as exc:
            raise ValueError("Another setup update or repair is already running") from exc

        with os.fdopen(os.open(installer, os.O_RDONLY | SAFE_OPEN), "rb") as installed:
            metadata = trusted_file(installed.fileno())
            original = installed.read()
            if not BUNDLE_HEADER.match(original) or original.count(b"\nverify_update_payload() {") != 1:
                raise ValueError("Unrecognized installed bundle layout; installer left unchanged")
            if b"\n" + FIXED_VERIFIER in original:
                return False
            if b"\n" + BROKEN_VERIFIER not in original:
                raise ValueError("Unrecognized installed verifier; installer left unchanged")
            repaired = original.replace(b"\n" + BROKEN_VERIFIER, b"\n" + FIXED_VERIFIER, 1)

            with tempfile.TemporaryDirectory(prefix=".nightly-repair.", dir=directory) as temporary:
                temporary = Path(temporary)
                staged = temporary / installer.name
                with staged.open("wb") as target:
                    target.write(repaired)
                    target.flush()
                    subprocess.run(
                        ["/bin/bash", "-n", "--", str(staged)], env={}, check=True,
                    )
                    os.fchown(target.fileno(), metadata.st_uid, metadata.st_gid)
                    os.fchmod(target.fileno(), stat.S_IMODE(metadata.st_mode))
                    for name in os.listxattr(installed.fileno()):
                        os.setxattr(target.fileno(), name, os.getxattr(installed.fileno(), name))
                    os.utime(target.fileno(), ns=(metadata.st_atime_ns, metadata.st_mtime_ns))
                    os.fsync(target.fileno())

                # Publish a complete, private backup without replacing an earlier one.
                directory_fd = os.open(directory, os.O_RDONLY | os.O_DIRECTORY)
                try:
                    save_backup(backup, temporary, original)
                    os.fsync(directory_fd)
                    current = installer.lstat()
                    if (current.st_dev, current.st_ino, current.st_ctime_ns) != (
                        metadata.st_dev, metadata.st_ino, metadata.st_ctime_ns
                    ):
                        raise ValueError("Installed bundle changed during repair; installer left unchanged")
                    os.replace(staged, installer)
                    os.fsync(directory_fd)
                finally:
                    os.close(directory_fd)
        return True
    finally:
        os.close(lock_fd)


def main():
    parser = argparse.ArgumentParser(
        description=f"Repair the known Nightly verifier in {INSTALLER} offline.",
        epilog="Run on the installed DietPi system: sudo python3 tools/repair-nightly.py",
    )
    parser.parse_args()
    if os.geteuid() != 0:
        parser.exit(1, "Run this repair as root: sudo python3 tools/repair-nightly.py\n")
    try:
        for directory in reversed(INSTALLER.parents):
            metadata = directory.lstat()
            if not stat.S_ISDIR(metadata.st_mode) or metadata.st_uid != 0 or metadata.st_mode & 0o022:
                raise ValueError(f"Unsafe installer directory: {directory}")
        if repair(INSTALLER):
            print(f"Repaired {INSTALLER}. Backup: {INSTALLER}{BACKUP_SUFFIX}")
        else:
            print(f"Nightly verifier already repaired: {INSTALLER}")
    except (OSError, ValueError, subprocess.CalledProcessError) as exc:
        parser.exit(1, f"Nightly repair stopped: {exc}\n")


if __name__ == "__main__":
    main()
