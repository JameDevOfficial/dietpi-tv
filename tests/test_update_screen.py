import io
import queue
import re
import shlex
import stat
import subprocess
import sys
import tempfile
import threading
import time
import types
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import Mock, patch

ROOT = Path(__file__).resolve().parents[1]
SOURCE = (ROOT / "modules" / "update-screen.sh").read_text()
PAYLOAD = re.search(
    r"cat > /usr/local/bin/tv-updates << 'PYEOF'\n(.*?)\nPYEOF",
    SOURCE,
    re.DOTALL,
)
if PAYLOAD is None:
    raise RuntimeError("Could not locate the update screen Python heredoc")
ASKPASS_PAYLOAD = re.search(
    r"cat > /usr/local/bin/tv-update-askpass << 'PYEOF'\n(.*?)\nPYEOF",
    SOURCE,
    re.DOTALL,
)
if ASKPASS_PAYLOAD is None:
    raise RuntimeError("Could not locate the graphical sudo askpass heredoc")
compile(ASKPASS_PAYLOAD.group(1), "tv-update-askpass", "exec")

fake_tk = types.ModuleType("tkinter")
fake_tk.__dict__["Tk"] = type("Tk", (), {})
fake_ui = types.ModuleType("tv_ui")
for name in (
    "AMBER",
    "BG_CANVAS",
    "BG_CARD",
    "BG_ELEVATED",
    "BG_FOCUS",
    "BORDER_SUB",
    "CORAL",
    "IVORY",
    "MINT",
    "STONE",
):
    setattr(fake_ui, name, name)
fake_ui.__dict__["PillBadge"] = object
fake_ui.__dict__["RoundedCard"] = object
with patch.dict(sys.modules, {"tkinter": fake_tk, "tv_ui": fake_ui}):
    UPDATE_SCREEN = types.ModuleType("update_screen_test")
    exec(compile(PAYLOAD.group(1), "tv-updates", "exec"), UPDATE_SCREEN.__dict__)


class UpdateScreenTests(unittest.TestCase):
    def make_process(self, pid=987654, returncode=0, output="", error_output=""):
        process = Mock()
        process.pid = pid
        process.returncode = returncode
        process.stdout = None
        process.stderr = None
        process.communicate.return_value = (output, error_output)
        return process

    def test_read_only_check_errors_use_plain_stderr_without_system_log_writes(self):
        installer_source = (ROOT / "installer.sh").read_text()
        error_function = re.search(r"(?ms)^err\(\) \{\n.*?^\}", installer_source)
        if error_function is None:
            raise AssertionError("Could not locate installer err() function")
        with tempfile.TemporaryDirectory() as directory:
            log_path = Path(directory) / "installer.log"
            shell_script = (
                f"RED=''\nNC=''\nLOG_FILE={shlex.quote(str(log_path))}\n"
                f"CHECK_UPDATE=true\n{error_function.group(0)}\n"
                "err 'Could not query GitHub releases.'\n"
            )
            result = subprocess.run(
                ["bash", "-c", shell_script],
                capture_output=True,
                text=True,
                check=False,
            )

        self.assertEqual(result.returncode, 0)
        self.assertIn("[ERR]  Could not query GitHub releases.", result.stderr)
        self.assertNotIn("\x1b[", result.stderr)
        self.assertFalse(log_path.exists())

    def test_heredoc_compiles_and_selects_only_the_requested_channel(self):
        self.assertEqual(
            UPDATE_SCREEN.build_check_command("stable"),
            ["bash", UPDATE_SCREEN.INSTALLER_PATH, "--check-update"],
        )
        self.assertEqual(
            UPDATE_SCREEN.build_check_command("pre-release"),
            ["bash", UPDATE_SCREEN.INSTALLER_PATH, "--check-update", "--pre-release"],
        )
        with self.assertRaises(ValueError):
            UPDATE_SCREEN.build_check_command("update")

    def test_apply_command_uses_only_fixed_update_arguments(self):
        self.assertEqual(
            UPDATE_SCREEN.build_apply_command("stable", "dietpi"),
            [
                "/usr/bin/sudo",
                "-A",
                "--",
                "/bin/bash",
                UPDATE_SCREEN.INSTALLER_PATH,
                "--update",
                "--in-app-update",
                "--session-user=dietpi",
            ],
        )
        prerelease_command = UPDATE_SCREEN.build_apply_command("pre-release", "tv-user")
        self.assertEqual(prerelease_command[-1], "--pre-release")
        with self.assertRaises(ValueError):
            UPDATE_SCREEN.build_apply_command("nightly", "dietpi")
        with self.assertRaises(ValueError):
            UPDATE_SCREEN.build_apply_command("stable", "--unsafe")

    def test_apply_task_requires_trusted_files_and_uses_graphical_sudo_askpass(self):
        task_output = queue.Queue()
        task = UPDATE_SCREEN.UpdateApplyTask(
            "pre-release",
            "tv-user",
            task_output,
            installer_path="/trusted/install.sh",
            askpass_path="/trusted/askpass",
            sudo_path="/usr/bin/sudo",
        )
        process = Mock()
        process.stdout = io.StringIO("Verified release\nProvisioning phase\n")
        process.wait.return_value = 0
        with (
            patch.object(
                UPDATE_SCREEN, "current_session_username", return_value="tv-user"
            ),
            patch.object(UPDATE_SCREEN, "is_root_managed_file", return_value=True),
            patch.object(
                UPDATE_SCREEN.subprocess, "Popen", return_value=process
            ) as popen,
        ):
            success, message = task.run()

        self.assertTrue(success)
        self.assertIn("completed", message)
        call = popen.call_args
        if call is None:
            self.fail("the authenticated updater was not launched")
        self.assertEqual(
            call.args[0],
            [
                "/usr/bin/sudo",
                "-A",
                "--",
                "/bin/bash",
                "/trusted/install.sh",
                "--update",
                "--in-app-update",
                "--session-user=tv-user",
                "--pre-release",
            ],
        )
        self.assertEqual(call.kwargs["env"]["SUDO_ASKPASS"], "/trusted/askpass")
        self.assertEqual(call.kwargs["stdout"], subprocess.PIPE)
        self.assertEqual(call.kwargs["stderr"], subprocess.STDOUT)
        self.assertFalse(call.kwargs["shell"])
        self.assertTrue(call.kwargs["start_new_session"])
        self.assertEqual(task_output.get_nowait(), ("output", "Verified release"))
        self.assertEqual(task_output.get_nowait(), ("output", "Provisioning phase"))

    def test_apply_task_refuses_another_session_account_before_spawning_sudo(self):
        task = UPDATE_SCREEN.UpdateApplyTask("stable", "other-user")
        with (
            patch.object(
                UPDATE_SCREEN, "current_session_username", return_value="dietpi"
            ),
            patch.object(UPDATE_SCREEN.subprocess, "Popen") as popen,
        ):
            success, message = task.run()

        self.assertFalse(success)
        self.assertIn("other than the current TV session", message)
        popen.assert_not_called()

    def test_root_managed_file_check_rejects_symlinks_and_accepts_safe_root_paths(self):
        with tempfile.TemporaryDirectory() as temporary_directory:
            target = Path(temporary_directory) / "target"
            link = Path(temporary_directory) / "link"
            target.write_text("payload", encoding="utf-8")
            link.symlink_to(target)
            self.assertFalse(UPDATE_SCREEN.is_root_managed_file(link))

        file_path = "/root/safe/update"
        safe_directories = {"/root/safe", "/root", "/"}

        def safe_lstat(path):
            path = str(path)
            if path == file_path:
                return SimpleNamespace(st_mode=stat.S_IFREG | 0o755, st_uid=0)
            if path in safe_directories:
                return SimpleNamespace(st_mode=stat.S_IFDIR | 0o755, st_uid=0)
            raise FileNotFoundError(path)

        with (
            patch.object(UPDATE_SCREEN.os, "lstat", side_effect=safe_lstat),
            patch.object(UPDATE_SCREEN.os, "access", return_value=True),
        ):
            self.assertTrue(
                UPDATE_SCREEN.is_root_managed_file(file_path, executable=True)
            )

        def writable_parent_lstat(path):
            path = str(path)
            if path == file_path:
                return SimpleNamespace(st_mode=stat.S_IFREG | 0o755, st_uid=0)
            if path == "/root/safe":
                return SimpleNamespace(st_mode=stat.S_IFDIR | 0o777, st_uid=0)
            if path in ("/root", "/"):
                return SimpleNamespace(st_mode=stat.S_IFDIR | 0o755, st_uid=0)
            raise FileNotFoundError(path)

        with patch.object(UPDATE_SCREEN.os, "lstat", side_effect=writable_parent_lstat):
            self.assertFalse(UPDATE_SCREEN.is_root_managed_file(file_path))

    def test_apply_task_refuses_untrusted_installer_before_spawning_sudo(self):
        task = UPDATE_SCREEN.UpdateApplyTask("stable", "dietpi")
        with (
            patch.object(
                UPDATE_SCREEN, "current_session_username", return_value="dietpi"
            ),
            patch.object(UPDATE_SCREEN, "is_root_managed_file", return_value=False),
            patch.object(UPDATE_SCREEN.subprocess, "Popen") as popen,
        ):
            success, message = task.run()

        self.assertFalse(success)
        self.assertIn("not root-managed", message)
        popen.assert_not_called()

    def test_check_uses_argv_new_session_and_bounded_communication(self):
        with tempfile.TemporaryDirectory() as directory:
            installer = Path(directory) / "install.sh"
            installer.touch()
            expected = ["bash", str(installer), "--check-update", "--pre-release"]
            process = self.make_process(output="Pre-release available: 2.0.0-rc1.")
            with patch.object(
                UPDATE_SCREEN.subprocess, "Popen", return_value=process
            ) as popen:
                success, message = UPDATE_SCREEN.run_update_check(
                    "pre-release", str(installer)
                )

        self.assertTrue(success)
        self.assertEqual(message, "Pre-release available: 2.0.0-rc1.")
        call = popen.call_args
        if call is None:
            self.fail("subprocess.Popen was not called")
        self.assertEqual(call.args[0], expected)
        self.assertIsInstance(call.args[0], list)
        self.assertEqual(
            call.kwargs,
            {
                "stdout": subprocess.PIPE,
                "stderr": subprocess.PIPE,
                "text": True,
                "shell": False,
                "start_new_session": True,
            },
        )
        process.communicate.assert_called_once()
        self.assertLessEqual(
            process.communicate.call_args.kwargs["timeout"],
            UPDATE_SCREEN.PROCESS_POLL_INTERVAL,
        )

    def test_missing_installer_returns_a_user_visible_error_without_spawning(self):
        with tempfile.TemporaryDirectory() as directory:
            missing_installer = str(Path(directory) / "missing-install.sh")
            with patch.object(UPDATE_SCREEN.subprocess, "Popen") as popen:
                success, message = UPDATE_SCREEN.run_update_check(
                    "stable", missing_installer
                )

        self.assertFalse(success)
        self.assertIn("canonical installer was not found", message)
        self.assertIn(missing_installer, message)
        popen.assert_not_called()

    def test_timeout_is_reported_and_process_group_is_terminated(self):
        with tempfile.TemporaryDirectory() as directory:
            installer = Path(directory) / "install.sh"
            installer.touch()
            process = self.make_process()
            process.communicate.side_effect = subprocess.TimeoutExpired(
                ["bash", str(installer), "--check-update"], 0.01
            )
            with (
                patch.object(UPDATE_SCREEN, "CHECK_TIMEOUT", 0.01),
                patch.object(UPDATE_SCREEN.subprocess, "Popen", return_value=process),
                patch.object(UPDATE_SCREEN, "process_group_exists", return_value=False),
                patch.object(UPDATE_SCREEN, "signal_process_group") as signal_group,
            ):
                success, message = UPDATE_SCREEN.run_update_check(
                    "stable", str(installer)
                )

        self.assertFalse(success)
        self.assertIn("timed out", message)
        self.assertIn("0.01 seconds", message)
        signal_group.assert_called_once_with(process.pid, UPDATE_SCREEN.signal.SIGTERM)
        process.wait.assert_called_once_with(timeout=UPDATE_SCREEN.PROCESS_WAIT_TIMEOUT)

    def test_process_group_cleanup_escalates_to_sigkill_after_bounded_grace(self):
        process = self.make_process(pid=123456)
        group = {"alive": True}
        signals = []

        def signal_group(_process_group_id, signal_number):
            signals.append(signal_number)
            if signal_number == UPDATE_SCREEN.signal.SIGKILL:
                group["alive"] = False

        with (
            patch.object(UPDATE_SCREEN, "PROCESS_TERM_GRACE", 0.01),
            patch.object(UPDATE_SCREEN, "PROCESS_KILL_GRACE", 0.01),
            patch.object(UPDATE_SCREEN, "PROCESS_POLL_INTERVAL", 0.001),
            patch.object(
                UPDATE_SCREEN,
                "process_group_exists",
                side_effect=lambda _process_group_id: group["alive"],
            ),
            patch.object(
                UPDATE_SCREEN, "signal_process_group", side_effect=signal_group
            ),
        ):
            UPDATE_SCREEN.terminate_process_group(process)

        self.assertEqual(
            signals,
            [UPDATE_SCREEN.signal.SIGTERM, UPDATE_SCREEN.signal.SIGKILL],
        )
        process.wait.assert_called_once_with(timeout=UPDATE_SCREEN.PROCESS_WAIT_TIMEOUT)

    def test_failed_result_is_labeled_with_the_channel_actually_checked(self):
        class StubLabel:
            def __init__(self):
                self.options = {}

            def configure(self, **options):
                self.options.update(options)

        class StubBadge:
            def __init__(self):
                self.options = None

            def set_badge(self, *args, **kwargs):
                self.options = (args, kwargs)

        screen = object.__new__(UPDATE_SCREEN.UpdateScreen)
        screen.status_badge = StubBadge()
        screen.result_label = StubLabel()
        UPDATE_SCREEN.UpdateScreen.show_result(
            screen, "pre-release", False, "Could not query GitHub releases."
        )

        self.assertEqual(
            screen.result_label.options["text"],
            "Pre-releases check:\nCould not query GitHub releases.",
        )
        self.assertEqual(screen.result_label.options["fg"], UPDATE_SCREEN.CORAL)
        badge_options = screen.status_badge.options
        if badge_options is None:
            self.fail("the error badge was not set")
        self.assertEqual(badge_options[0], ("PRE-RELEASE CHECK FAILED",))

    def test_channel_selection_is_ignored_while_a_check_is_running(self):
        screen = object.__new__(UPDATE_SCREEN.UpdateScreen)
        screen.checking = True
        screen.applying = False
        screen.selected_channel = "stable"
        screen.focus_index = 0
        screen.option_rows = [("stable",), ("pre-release",), ("check",)]
        screen.refresh_rows = Mock()

        self.assertEqual(UPDATE_SCREEN.UpdateScreen.select_prerelease(screen), "break")
        self.assertEqual(UPDATE_SCREEN.UpdateScreen.activate(screen), "break")
        self.assertEqual(screen.selected_channel, "stable")
        screen.refresh_rows.assert_not_called()

    def test_apply_is_available_only_after_successful_check_of_selected_channel(self):
        screen = object.__new__(UPDATE_SCREEN.UpdateScreen)
        screen.session_user = "dietpi"
        screen.selected_channel = "stable"
        screen.last_check_channel = "stable"
        screen.last_check_success = False
        self.assertFalse(UPDATE_SCREEN.UpdateScreen.can_apply_update(screen))

        screen.last_check_success = True
        self.assertTrue(UPDATE_SCREEN.UpdateScreen.can_apply_update(screen))
        screen.selected_channel = "pre-release"
        self.assertFalse(UPDATE_SCREEN.UpdateScreen.can_apply_update(screen))
        screen.session_user = None
        self.assertFalse(UPDATE_SCREEN.UpdateScreen.can_apply_update(screen))

    def test_current_session_user_accepts_a_valid_nonroot_account(self):
        with (
            patch.object(UPDATE_SCREEN.os, "geteuid", return_value=1000),
            patch.object(UPDATE_SCREEN.os, "getuid", return_value=65001),
            patch.object(
                UPDATE_SCREEN.pwd,
                "getpwuid",
                return_value=SimpleNamespace(pw_uid=65001, pw_name="tv-user"),
            ),
        ):
            self.assertEqual(UPDATE_SCREEN.current_session_username(), "tv-user")

    def test_missing_session_user_has_a_specific_apply_unavailable_message(self):
        screen = object.__new__(UPDATE_SCREEN.UpdateScreen)
        screen.session_user = None
        screen.result_label = Mock()

        UPDATE_SCREEN.UpdateScreen.confirm_apply(screen)

        self.assertIn(
            "valid non-root TV session account",
            screen.result_label.configure.call_args.kwargs["text"],
        )

    def test_back_does_not_interrupt_or_close_during_apply(self):
        screen = object.__new__(UPDATE_SCREEN.UpdateScreen)
        screen.applying = True
        screen.result_label = Mock()
        screen.destroy = Mock()

        self.assertEqual(UPDATE_SCREEN.UpdateScreen.close(screen), "break")

        screen.result_label.configure.assert_called_once()
        screen.destroy.assert_not_called()

    def test_close_cancels_the_active_check_task(self):
        screen = object.__new__(UPDATE_SCREEN.UpdateScreen)
        screen.closing = False
        screen.applying = False
        task = Mock()
        screen.check_task = task
        screen.check_thread = Mock()
        screen.check_thread.is_alive.return_value = False
        screen.after = Mock()
        screen.destroy = Mock()

        UPDATE_SCREEN.UpdateScreen.close(screen)

        task.cancel.assert_called_once_with()
        screen.destroy.assert_called_once_with()
        self.assertTrue(screen.closing)

    def test_close_waits_for_worker_cleanup_before_destroying_the_tk_loop(self):
        screen = object.__new__(UPDATE_SCREEN.UpdateScreen)
        screen.closing = False
        screen.applying = False
        screen.check_task = Mock()
        screen.check_thread = Mock()
        screen.check_thread.is_alive.side_effect = [True, False]
        screen.after = Mock()
        screen.destroy = Mock()

        UPDATE_SCREEN.UpdateScreen.close(screen)

        screen.check_task.cancel.assert_called_once_with()
        screen.after.assert_called_once_with(50, screen.wait_for_check_cleanup)
        screen.destroy.assert_not_called()

        UPDATE_SCREEN.UpdateScreen.wait_for_check_cleanup(screen)

        screen.destroy.assert_called_once_with()
        self.assertIsNone(screen.check_task)
        self.assertIsNone(screen.check_thread)

    def test_close_cancels_a_real_process_group_and_its_child(self):
        with tempfile.TemporaryDirectory() as directory:
            installer = Path(directory) / "install.sh"
            child_pid_path = Path(directory) / "child.pid"
            python_code = (
                "import subprocess, sys, time; "
                "child = subprocess.Popen([sys.executable, '-c', "
                "'import time; time.sleep(60)']); "
                f"open({str(child_pid_path)!r}, 'w').write(str(child.pid)); "
                "time.sleep(60)"
            )
            installer.write_text(
                "#!/usr/bin/env bash\npython3 -c " + shlex.quote(python_code) + "\n",
                encoding="utf-8",
            )
            task = UPDATE_SCREEN.UpdateCheckTask("stable", str(installer))
            result = []
            worker = threading.Thread(
                target=lambda: result.append(task.run()), daemon=True
            )
            worker.start()

            try:
                deadline = time.monotonic() + 5
                while not child_pid_path.exists() and time.monotonic() < deadline:
                    time.sleep(0.02)
                self.assertTrue(child_pid_path.exists(), "test child did not start")
                child_pid = int(child_pid_path.read_text(encoding="utf-8"))

                task.cancel()
                worker.join(timeout=5)
                self.assertFalse(
                    worker.is_alive(), "canceled check worker did not finish"
                )
                self.assertTrue(result)
                self.assertFalse(result[0][0])
                self.assertIn("canceled", result[0][1])

                process_stat = Path(f"/proc/{child_pid}/stat")
                deadline = time.monotonic() + 2
                while process_stat.exists() and time.monotonic() < deadline:
                    stat = process_stat.read_text(encoding="utf-8")
                    state = stat.rsplit(")", 1)[1].strip().split()[0]
                    if state in ("Z", "X"):
                        break
                    time.sleep(0.02)
                if process_stat.exists():
                    stat = process_stat.read_text(encoding="utf-8")
                    state = stat.rsplit(")", 1)[1].strip().split()[0]
                    self.assertIn(state, ("Z", "X"), "child process was left running")
            finally:
                task.cancel()
                worker.join(timeout=5)

    def test_check_is_started_on_a_daemon_worker_thread(self):
        class StubBadge:
            def set_badge(self, *_args, **_kwargs):
                pass

        class StubLabel:
            def configure(self, **_options):
                pass

        screen = object.__new__(UPDATE_SCREEN.UpdateScreen)
        screen.checking = False
        screen.applying = False
        screen.selected_channel = "stable"
        screen.refresh_rows = Mock()
        screen.status_badge = StubBadge()
        screen.result_label = StubLabel()
        screen.after = Mock()
        task = Mock()

        with (
            patch.object(UPDATE_SCREEN, "UpdateCheckTask", return_value=task),
            patch.object(UPDATE_SCREEN.threading, "Thread") as thread,
        ):
            screen.start_check()

        self.assertIs(screen.check_task, task)
        thread.assert_called_once_with(
            target=screen.check_worker, args=("stable", task), daemon=True
        )
        thread.return_value.start.assert_called_once_with()
        screen.after.assert_called_once_with(100, screen.poll_result)


if __name__ == "__main__":
    unittest.main()
