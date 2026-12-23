import fcntl
import hashlib
import os
from pathlib import Path
import runpy
import stat
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[1]
TOOL = runpy.run_path(str(ROOT / "tools/repair-nightly.py"))
BROKEN = TOOL["BROKEN_VERIFIER"]
FIXED = TOOL["FIXED_VERIFIER"]
repair = TOOL["repair"]
VERSION = "0.0.0-nightly.15.1"
HEADER = b"""#!/usr/bin/env bash
set -Eeuo pipefail

SCRIPT_PATH="$(realpath "$0")"
PROJECT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
MODULE_DIR="$PROJECT_DIR/modules"
GITHUB_REPOSITORY="${TV_SETUP_GITHUB_REPOSITORY:-JameDevOfficial/dietpi-tv}"
INSTALLER_HOME="/usr/local/lib/dietpi-tv-setup"
VERSION_DIR="/usr/local/share/dietpi-tv-setup"
INSTALLER_VERSION="0.0.0-nightly.15.1"
LOG_FILE="/var/log/dietpi-tv-setup.log"
"""
CAPABILITY = b'IN_APP_UPDATE_CAPABILITY="preserve-session-v1"\n'


class NightlyRepairTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.directory = Path(temporary.name)
        self.installer = self.directory / "install.sh"
        self.backup = self.installer.with_name("install.sh" + TOOL["BACKUP_SUFFIX"])
        self.original = HEADER + CAPABILITY + b"\n" + BROKEN + b"echo should-not-run\n"
        self.installer.write_bytes(self.original)
        self.installer.chmod(0o750)

    def test_atomically_replaces_only_the_verifier_and_leaves_metadata(self):
        version_file = self.directory / "VERSION"
        repository_file = self.directory / "repository"
        version_file.write_text(VERSION + "\n")
        repository_file.write_text("JameDevOfficial/dietpi-tv\n")
        before = self.installer.stat()
        with self.installer.open("rb") as old_inode:
            self.assertTrue(repair(self.installer))
            self.assertEqual(old_inode.read(), self.original)
        self.assertEqual(self.installer.read_bytes(), self.original.replace(BROKEN, FIXED))
        after = self.installer.stat()
        self.assertEqual(after.st_mode, before.st_mode)
        self.assertEqual(after.st_uid, before.st_uid)
        self.assertEqual(after.st_gid, before.st_gid)
        self.assertEqual(after.st_mtime_ns, before.st_mtime_ns)
        self.assertEqual(version_file.read_text(), VERSION + "\n")
        self.assertEqual(repository_file.read_text(), "JameDevOfficial/dietpi-tv\n")
        self.assertEqual(self.backup.read_bytes(), self.original)
        backup_stat = self.backup.stat()
        self.assertEqual(backup_stat.st_uid, os.geteuid())
        self.assertEqual(stat.S_IMODE(backup_stat.st_mode), 0o600)
        self.assertFalse(repair(self.installer))
        self.assertEqual(self.installer.stat().st_ino, after.st_ino)
        self.assertEqual(self.backup.stat().st_ino, backup_stat.st_ino)

    def test_refuses_unrecognized_layouts_and_syntax_errors(self):
        for contents, error in (
            (self.original.replace(HEADER, b"#!/usr/bin/env bash\n"), ValueError),
            (self.original.replace(b"sha256sum", b"shasum"), ValueError),
            (self.original + BROKEN, ValueError),
            (self.original + b"if true; then\n", subprocess.CalledProcessError),
        ):
            with self.subTest(error=error, length=len(contents)):
                self.installer.write_bytes(contents)
                with self.assertRaises(error):
                    repair(self.installer)
                self.assertEqual(self.installer.read_bytes(), contents)
                self.assertFalse(self.backup.exists())

    def test_reuses_matching_backup_but_refuses_a_mismatch(self):
        self.backup.write_bytes(b"other backup")
        self.backup.chmod(0o600)
        with self.assertRaisesRegex(ValueError, "Existing backup does not match"):
            repair(self.installer)
        self.assertEqual(self.installer.read_bytes(), self.original)
        self.assertEqual(self.backup.read_bytes(), b"other backup")
        self.backup.write_bytes(self.original)
        prior_inode = self.backup.stat().st_ino
        self.assertTrue(repair(self.installer))
        self.assertEqual(self.backup.stat().st_ino, prior_inode)

    def test_respects_update_lock(self):
        with (self.directory / ".update.lock").open("wb") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            with self.assertRaisesRegex(ValueError, "already running"):
                repair(self.installer)
        self.assertEqual(self.installer.read_bytes(), self.original)
        self.assertFalse(self.backup.exists())

    def test_refuses_installer_symlink(self):
        separate = self.installer.rename(self.directory / "other")
        self.installer.symlink_to(separate)
        with self.assertRaises(OSError):
            repair(self.installer)
        self.assertTrue(self.installer.is_symlink())
        self.assertEqual(separate.read_bytes(), self.original)
        self.assertFalse(self.backup.exists())

    def test_repaired_verifier_preserves_version_checksum_and_capability_checks(self):
        self.assertTrue(repair(self.installer))
        verifier = self.installer.read_bytes().split(b"\nverify_update_payload()", 1)[1]
        verifier = b"verify_update_payload()" + verifier.split(b"\necho should-not-run", 1)[0]
        payload = self.directory / "download.sh"
        checksum = self.directory / "download.sh.sha256"
        script = b"""
err() { printf '%s\\n' "$*" >&2; }
download_supports_session_preserving_update() {
    grep -Fqx 'IN_APP_UPDATE_CAPABILITY="preserve-session-v1"' "$1"
}
""" + verifier + b"""
IN_APP_UPDATE=true
LATEST_TAG=nightly
LATEST_VERSION=$3
CHECKED_VERSION=$3
CHECKED_CHECKSUM=$4
verify_update_payload "$1" "$2"
"""
        for contents, recorded, checked, error in (
            (HEADER + CAPABILITY, None, None, None),
            (HEADER + CAPABILITY, "0" * 64, None, "Checksum verification failed"),
            (HEADER + CAPABILITY, None, "0" * 64, "checked installer has changed"),
            (HEADER.replace(b"15.1", b"14.1") + CAPABILITY, None, None, "checked version"),
            (HEADER.replace(b"15.1", b"14.1") + HEADER + CAPABILITY, None, None, "checked version"),
            (HEADER, None, None, "does not support session-preserving"),
        ):
            with self.subTest(error=error):
                payload.write_bytes(contents)
                actual = hashlib.sha256(contents).hexdigest()
                checksum.write_text(f"{recorded or actual}  {payload.name}\n")
                result = subprocess.run(
                    ["/bin/bash", "-c", script, "bash", str(payload), str(checksum), VERSION, checked or actual],
                    capture_output=True,
                )
                self.assertEqual(result.returncode, int(error is not None), result.stderr)
                if error:
                    self.assertIn(error.encode(), result.stderr)


if __name__ == "__main__":
    unittest.main()
