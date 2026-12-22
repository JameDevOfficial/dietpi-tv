import getpass
import hashlib
import pwd
import re
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
INSTALLER_SOURCE = (ROOT / "installer.sh").read_text()
PARSER = re.search(r"(?ms)^UPDATE_REQUESTED=false\n.*?^done$", INSTALLER_SOURCE)
SESSION_USER_VALIDATOR = re.search(
    r"(?ms)^valid_session_user\(\) \{\n.*?^\}", INSTALLER_SOURCE
)
VALIDATION = re.search(
    r'(?ms)^if \[\[ "\$IN_APP_UPDATE" == "true" \]\]; then\n.*?^fi\n(?=\nif \[\[ "\$CHECK_UPDATE")',
    INSTALLER_SOURCE,
)
CAPABILITY_CHECK = re.search(
    r"(?ms)^download_supports_session_preserving_update\(\) \{\n.*?^\}",
    INSTALLER_SOURCE,
)
VERIFY_PAYLOAD = re.search(
    r"(?ms)^verify_update_payload\(\) \{\n.*?^\}", INSTALLER_SOURCE
)
FORWARDING = re.search(
    r'(?ms)^    local forwarded_args=.*?^    fi\n(?=    if \[\[ "\$LATEST_IS_PRERELEASE")',
    INSTALLER_SOURCE,
)
if (
    PARSER is None
    or SESSION_USER_VALIDATOR is None
    or VALIDATION is None
    or CAPABILITY_CHECK is None
    or VERIFY_PAYLOAD is None
    or FORWARDING is None
):
    raise RuntimeError("Could not locate updater argument handling in installer.sh")


class UpdateCliTests(unittest.TestCase):
    def run_bash(self, script, *arguments):
        return subprocess.run(
            ["bash", "-c", script, "bash", *arguments],
            capture_output=True,
            text=True,
            check=False,
        )

    def test_installer_parses_in_app_and_session_preservation_flags(self):
        setup = (
            "NON_INTERACTIVE=false\n"
            "IN_APP_UPDATE=false\n"
            "PRESERVE_SESSION_SETTINGS=false\n"
            'SESSION_USER=""\n'
        )
        report = (
            "printf '%s|%s|%s|%s|%s\\n' \"$UPDATE_REQUESTED\" "
            '"$IN_APP_UPDATE" "$PRESERVE_SESSION_SETTINGS" '
            '"$SESSION_USER" "$USE_PRERELEASE"\n'
        )
        result = self.run_bash(
            setup + PARSER.group(0) + "\n" + report,
            "--update",
            "--in-app-update",
            "--session-user=dietpi",
            "--pre-release",
        )

        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout.strip(), "true|true|false|dietpi|true")

    def test_in_app_and_preserve_modes_require_an_existing_valid_session_account(self):
        username = getpass.getuser()
        if username == "root":
            candidates = [
                entry.pw_name for entry in pwd.getpwall() if entry.pw_uid != 0
            ]
            if not candidates:
                self.skipTest("no non-root account is available for this test")
            username = candidates[0]
        setup = (
            "NON_INTERACTIVE=false\n"
            "IN_APP_UPDATE=false\n"
            "PRESERVE_SESSION_SETTINGS=false\n"
            'SESSION_USER=""\n' + SESSION_USER_VALIDATOR.group(0) + "\n"
        )
        validation_script = (
            'err() { printf "[ERR] %s\\n" "$*" >&2; }\n'
            + VALIDATION.group(0)
            + "\nprintf 'VALID\\n'\n"
        )
        valid_in_app = setup + PARSER.group(0) + "\n" + validation_script
        result = self.run_bash(
            valid_in_app,
            "--update",
            "--in-app-update",
            f"--session-user={username}",
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("VALID", result.stdout)

        invalid_result = self.run_bash(
            valid_in_app,
            "--update",
            "--in-app-update",
            "--session-user=--invalid",
        )
        self.assertEqual(invalid_result.returncode, 2)
        self.assertIn("valid existing", invalid_result.stderr)

        preserve_mode = setup + PARSER.group(0) + "\n" + validation_script
        preserve_result = self.run_bash(
            preserve_mode,
            "--non-interactive",
            "--preserve-session-settings",
            f"--session-user={username}",
        )
        self.assertEqual(preserve_result.returncode, 0, preserve_result.stderr)
        self.assertIn("VALID", preserve_result.stdout)

    def test_in_app_update_rejects_downloads_without_session_preservation_support(self):
        with tempfile.TemporaryDirectory() as temporary_directory:
            supported = Path(temporary_directory) / "supported-install.sh"
            unsupported = Path(temporary_directory) / "older-install.sh"
            supported.write_text(
                'IN_APP_UPDATE_CAPABILITY="preserve-session-v1"\n', encoding="utf-8"
            )
            unsupported.write_text("echo older release\n", encoding="utf-8")
            script = (
                CAPABILITY_CHECK.group(0)
                + '\nif download_supports_session_preserving_update "$1"; then '
                + "printf 'supported\\n'; else printf 'unsupported\\n'; fi\n"
            )
            supported_result = self.run_bash(script, str(supported))
            unsupported_result = self.run_bash(script, str(unsupported))

        self.assertEqual(supported_result.returncode, 0, supported_result.stderr)
        self.assertEqual(supported_result.stdout.strip(), "supported")
        self.assertEqual(unsupported_result.returncode, 0, unsupported_result.stderr)
        self.assertEqual(unsupported_result.stdout.strip(), "unsupported")
        self.assertIn(
            "does not support session-preserving in-app updates", INSTALLER_SOURCE
        )

    def test_checksum_and_capability_validation_precede_child_execution(self):
        verifier = VERIFY_PAYLOAD.group(0)
        checksum_position = verifier.index("actual_checksum=$(sha256sum")
        capability_position = verifier.index(
            "download_supports_session_preserving_update"
        )
        self.assertLess(checksum_position, capability_position)
        validation_call = INSTALLER_SOURCE.index(
            'if ! verify_update_payload "$temporary_installer" "$checksum_file"; then'
        )
        execution_call = INSTALLER_SOURCE.index('if bash "$temporary_installer"')
        self.assertLess(validation_call, execution_call)

    def test_payload_verifier_blocks_bad_checksum_and_unsupported_in_app_release(self):
        with tempfile.TemporaryDirectory() as temporary_directory:
            supported = Path(temporary_directory) / "supported-install.sh"
            unsupported = Path(temporary_directory) / "older-install.sh"
            checksum = Path(temporary_directory) / "supported.sha256"
            unsupported_checksum = Path(temporary_directory) / "unsupported.sha256"
            supported_contents = 'IN_APP_UPDATE_CAPABILITY="preserve-session-v1"\n'
            unsupported_contents = "echo older release\n"
            supported.write_text(supported_contents, encoding="utf-8")
            unsupported.write_text(unsupported_contents, encoding="utf-8")
            digest = hashlib.sha256(supported_contents.encode()).hexdigest()
            checksum.write_text(f"{digest}  install.sh\n", encoding="utf-8")
            unsupported_digest = hashlib.sha256(
                unsupported_contents.encode()
            ).hexdigest()
            unsupported_checksum.write_text(
                f"{unsupported_digest}  install.sh\n", encoding="utf-8"
            )
            bad_checksum = Path(temporary_directory) / "bad.sha256"
            bad_checksum.write_text(f"{'0' * 64}  install.sh\n", encoding="utf-8")
            functions = (
                'err() { printf "[ERR] %s\\n" "$*" >&2; }\n'
                "IN_APP_UPDATE=true\nLATEST_TAG=latest\nLATEST_VERSION=1.2.3\n"
                + CAPABILITY_CHECK.group(0)
                + "\n"
                + VERIFY_PAYLOAD.group(0)
                + '\nverify_update_payload "$1" "$2"\n'
            )
            supported_result = self.run_bash(functions, str(supported), str(checksum))
            unsupported_result = self.run_bash(
                functions, str(unsupported), str(unsupported_checksum)
            )
            checksum_result = self.run_bash(
                functions, str(supported), str(bad_checksum)
            )

        self.assertEqual(supported_result.returncode, 0, supported_result.stderr)
        self.assertEqual(unsupported_result.returncode, 1)
        self.assertIn("does not support session-preserving", unsupported_result.stderr)
        self.assertEqual(checksum_result.returncode, 1)
        self.assertIn("Checksum verification failed", checksum_result.stderr)

    def test_in_app_update_forwards_fixed_noninteractive_session_arguments(self):
        function = (
            "forward_update_args() {\n"
            "    IN_APP_UPDATE=true\n"
            '    SESSION_USER="tv-user"\n'
            + FORWARDING.group(0)
            + "    printf '%s\\n' \"${forwarded_args[@]}\"\n"
            "}\n"
            "forward_update_args\n"
        )
        result = self.run_bash(function)

        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(
            result.stdout.splitlines(),
            [
                "--non-interactive",
                "--preserve-session-settings",
                "--session-user=tv-user",
            ],
        )


if __name__ == "__main__":
    unittest.main()
