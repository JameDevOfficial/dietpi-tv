import getpass
import hashlib
import json
import os
import pwd
import re
import shlex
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
    r'(?ms)^    local forwarded_args=.*?^    fi\n(?=    printf .*Starting DietPi)',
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

    def updater_functions(self):
        begin = INSTALLER_SOURCE.index("download_supports_session_preserving_update()")
        end = INSTALLER_SOURCE.index("generate_diagnostic_report()")
        return (
            "set -o pipefail\n"
            'err() { printf "[ERR] %s\\n" "$*" >&2; }\n'
            + INSTALLER_SOURCE[begin:end]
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
            '"$SESSION_USER" "$WANTS_PRERELEASE"\n'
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
            'SESSION_USER=""\n'
            + SESSION_USER_VALIDATOR.group(0) + "\n" + self.updater_functions()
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
            "--checked-tag=nightly",
            "--checked-version=2.0.0-nightly",
            f"--checked-checksum={'a' * 64}",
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

        unpinned = self.run_bash(
            valid_in_app, "--update", "--in-app-update", f"--session-user={username}"
        )
        self.assertEqual(unpinned.returncode, 2)
        self.assertIn("successful channel check", unpinned.stderr)

        preserve_mode = setup + PARSER.group(0) + "\n" + validation_script
        preserve_result = self.run_bash(
            preserve_mode,
            "--non-interactive",
            "--preserve-session-settings",
            f"--session-user={username}",
        )
        self.assertEqual(preserve_result.returncode, 0, preserve_result.stderr)
        self.assertIn("VALID", preserve_result.stdout)

    def test_explicit_channel_flags_select_one_channel(self):
        setup = (
            "NON_INTERACTIVE=false IN_APP_UPDATE=false PRESERVE_SESSION_SETTINGS=false SESSION_USER=''\n"
            + self.updater_functions() + PARSER.group(0) + "\n"
            + VALIDATION.group(0) + '\nprintf "%s|%s\\n" "$UPDATE_CHANNEL" "$UPDATE_REQUESTED"\n'
        )
        for args, expected in (
            (("--check-update",), "stable|false"),
            (("--check-update", "--pre-release"), "pre-release|false"),
            (("--check-update", "--nightly"), "nightly|false"),
            (("--update-nightly",), "nightly|true"),
        ):
            with self.subTest(args=args):
                result = self.run_bash(setup, *args)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(result.stdout.strip(), expected)

        conflict = self.run_bash(setup, "--check-update", "--pre-release", "--nightly")
        self.assertEqual(conflict.returncode, 2)
        self.assertIn("one channel at a time", conflict.stderr)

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

    def mock_release_api(self):
        def release(tag, prerelease=True, body=""):
            base = f"https://github.com/tv/setup/releases/download/{tag}"
            return {
                "tag_name": tag,
                "prerelease": prerelease,
                "body": body,
                "assets": [
                    {"name": name, "browser_download_url": f"{base}/{name}"}
                    for name in ("install.sh", "install.sh.sha256")
                ],
            }

        nightly = release("nightly", body="Installer version: 2.0.0-nightly.7")
        prereleases = [nightly, release("v1.9.0-rc.3"), release("v1.8.0", False)]
        return (
            f"nightly_json={shlex.quote(json.dumps(nightly))}\n"
            f"prerelease_json={shlex.quote(json.dumps(prereleases))}\n"
            """
curl() {
    case "$*" in
        */releases/latest) printf '{}\\n%s' "${STABLE_HTTP_STATUS:-404}" ;;
        */releases/tags/nightly) printf '%s\\n200' "$nightly_json" ;;
        */releases\\?per_page=100) printf '%s\\n200' "$prerelease_json" ;;
        */install.sh.sha256) printf '%064d  install.sh\\n' 0 ;;
        *) printf 'Unexpected curl call: %s\\n' "$*" >&2; return 1 ;;
    esac
}
"""
        )

    def test_channels_do_not_fall_back_and_only_available_results_include_a_pin(self):
        with tempfile.TemporaryDirectory() as directory:
            version_dir = Path(directory)
            (version_dir / "VERSION").write_text("1.9.0-rc.3\n")
            script = (
                self.updater_functions() + self.mock_release_api()
                + f"VERSION_DIR={shlex.quote(directory)}\n"
                + 'UPDATE_CHANNEL="$1"\nCHECK_DETAILS="$2"\ncheck_for_update tv/setup\n'
            )
            stable = self.run_bash(script, "stable", "false")
            unavailable = self.run_bash(script, "stable", "true")
            prerelease = self.run_bash(script, "pre-release", "true")
            nightly = self.run_bash(script, "nightly", "true")
            forbidden = self.run_bash("STABLE_HTTP_STATUS=403\n" + script, "stable", "true")
            rate_limited = self.run_bash("STABLE_HTTP_STATUS=429\n" + script, "stable", "true")
        self.assertEqual(stable.returncode, 0, stable.stderr)
        self.assertIn("No stable release", stable.stdout)
        self.assertIn("--nightly", stable.stdout)
        self.assertEqual(unavailable.stdout.strip(), "unavailable\t1.9.0-rc.3")
        self.assertEqual(prerelease.stdout.strip(), "current\t1.9.0-rc.3\t1.9.0-rc.3")
        self.assertEqual(
            nightly.stdout.strip(),
            f"available\t1.9.0-rc.3\t2.0.0-nightly.7\tnightly\t{'0' * 64}",
        )
        self.assertEqual(forbidden.returncode, 1)
        self.assertIn("HTTP 403", forbidden.stderr)
        self.assertNotIn("rate limit", forbidden.stderr)
        self.assertEqual(rate_limited.returncode, 1)
        self.assertIn("GitHub API rate limit reached", rate_limited.stderr)
        self.assertNotIn("No stable", rate_limited.stderr)

    def test_release_lookup_distinguishes_dns_errors_from_other_transport_failures(self):
        script = self.updater_functions() + """
curl() {
    printf '\\n000'
    return "$curl_exit"
}
curl_exit="$1"
CHECK_DETAILS=true
UPDATE_CHANNEL=nightly
VERSION_DIR=/dev/null
"$2" tv/setup
"""
        for curl_exit, diagnostic in (
            ("5", "DNS could not resolve the proxy"),
            ("6", "DNS lookup failed while reaching GitHub (api.github.com)"),
            ("28", "Could not reach GitHub releases"),
        ):
            for entry_point in ("check_for_update", "update_installer"):
                with self.subTest(curl_exit=curl_exit, entry_point=entry_point):
                    result = self.run_bash(script, curl_exit, entry_point)
                    self.assertEqual(result.returncode, 1)
                    self.assertIn(diagnostic, result.stderr)
                    self.assertNotIn("rate limit", result.stderr)
                    self.assertNotIn("Downloading", result.stdout)

    def test_rolling_version_change_is_refused_before_download_or_provisioning(self):
        result = self.run_bash(
            self.updater_functions() + self.mock_release_api()
            + """
UPDATE_CHANNEL=nightly
IN_APP_UPDATE=true
CHECKED_TAG=nightly
CHECKED_VERSION=2.0.0-nightly.6
update_installer tv/setup
"""
        )
        self.assertEqual(result.returncode, 1)
        self.assertIn("changed to 2.0.0-nightly.7", result.stderr)
        self.assertNotIn("Downloading", result.stdout)
        self.assertNotIn("Unexpected curl call", result.stderr)

    def test_payload_requires_both_the_checked_checksum_and_embedded_version(self):
        version = "2.0.0-nightly.7"
        with tempfile.TemporaryDirectory() as directory:
            installer = Path(directory) / "install.sh"
            checksum = Path(directory) / "install.sh.sha256"
            subprocess.run(
                ["bash", str(ROOT / "build-installer.sh"), str(installer)],
                env={
                    **os.environ,
                    "TV_SETUP_VERSION": version,
                    "TV_SETUP_GITHUB_REPOSITORY": "tv/setup",
                },
                capture_output=True,
                text=True,
                check=True,
            )
            payload = installer.read_bytes()
            script = (
                self.updater_functions()
                + f"LATEST_TAG=nightly LATEST_VERSION={version} IN_APP_UPDATE=true\n"
                + 'CHECKED_VERSION="$3" CHECKED_CHECKSUM="$4"\nverify_update_payload "$1" "$2"\n'
            )

            def verify(contents, checked_version=version, pin=None):
                installer.write_bytes(contents)
                digest = hashlib.sha256(contents).hexdigest()
                checksum.write_text(f"{digest}  install.sh\n")
                return self.run_bash(
                    script, str(installer), str(checksum), checked_version, pin or digest
                )

            passed = verify(payload)
            changed = verify(payload, pin="0" * 64)
            mismatched = verify(payload, checked_version="2.0.0-nightly.6")
            declaration = f'INSTALLER_VERSION="{version}"\n'.encode()
            late_match = verify(payload.replace(declaration, b"", 1) + declaration)
            duplicate = verify(payload.replace(declaration, declaration * 2, 1))
        self.assertEqual(passed.returncode, 0, passed.stderr)
        self.assertEqual(changed.returncode, 1)
        self.assertIn("checked installer has changed", changed.stderr)
        for rejected in (mismatched, late_match, duplicate):
            self.assertEqual(rejected.returncode, 1)
            self.assertIn("does not match the checked version", rejected.stderr)


if __name__ == "__main__":
    unittest.main()
