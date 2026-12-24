# --- Fullscreen update checker and authenticated apply screen ---
log "Installing update screen and graphical sudo askpass..."
cat > /usr/local/bin/tv-update-askpass << 'PYEOF'
#!/usr/bin/env python3
import sys
import tkinter as tk

sys.path.insert(0, "/usr/local/lib")
from tv_surface import ACCENT, DIM, FOCUS, INK, SURFACE, TEXT


ALPHA_ROWS = ("1234567890", "qwertyuiop", "asdfghjkl", "zxcvbnm-_.")
SYMBOL_ROWS = ("!@#$%^&*()", "`~[]{}\\|", ";:'\"<>,./?", "&-=+%")
CONTROL_KEYS = ("SHIFT", "ABC/SYM", "SPACE", "BACKSPACE", "CLEAR", "CANCEL", "OK")
CONTROL_SPANS = (1, 1, 2, 2, 1, 1, 2)


def main():
    answer = {"password": None}
    state = {
        "symbols": False,
        "shifted": False,
        "focus_row": len(ALPHA_ROWS),
        "focus_index": CONTROL_KEYS.index("CANCEL"),
    }
    root = tk.Tk()
    root.title("Administrator authentication")
    root.configure(bg=INK)
    root.resizable(False, False)
    width = min(1060, round(root.winfo_screenwidth() * 0.9))
    height = min(680, round(root.winfo_screenheight() * 0.88))
    scale = min(width / 1060, height / 680)

    def font(size, weight="normal"):
        return "DejaVu Sans", -max(12, round(size * scale)), weight

    x = max(0, (root.winfo_screenwidth() - width) // 2)
    y = max(0, (root.winfo_screenheight() - height) // 2)
    root.geometry(f"{width}x{height}+{x}+{y}")
    root.attributes("-topmost", True)

    tk.Label(
        root,
        text="Administrator password",
        font=font(34, "bold"),
        fg=TEXT,
        bg=INK,
    ).pack(pady=(round(height * 0.036), 4))
    tk.Label(
        root,
        text="Use the on-screen keys, or type the password and press Enter.",
        font=font(19),
        fg=DIM,
        bg=INK,
    ).pack(pady=(0, 10))
    password = tk.Entry(
        root, show="•", font=font(28), bg=SURFACE, fg=TEXT, insertbackground=ACCENT,
        relief="flat", highlightthickness=2, highlightbackground=SURFACE,
        highlightcolor=ACCENT, exportselection=False,
    )
    password.pack(fill="x", padx=round(width * 0.2), pady=(0, 14), ipady=8)
    keyboard = tk.Frame(root, bg=INK)
    keyboard.pack(fill="both", expand=True, padx=round(width * 0.06))
    for column in range(sum(CONTROL_SPANS)):
        keyboard.columnconfigure(column, weight=1, uniform="key")
    for row in range(len(ALPHA_ROWS) + 1):
        keyboard.rowconfigure(row, weight=1, uniform="key")
    tk.Label(
        root, text="↑ ↓ ← →  Move     OK  Select     Esc  Cancel     •     Physical keyboard supported",
        font=font(17), fg=DIM, bg=INK,
    ).pack(pady=(10, round(height * 0.025)))
    focus_rows = []

    def highlight_focus(row_index, index):
        for r, row in enumerate(focus_rows):
            for c, (button, _) in enumerate(row):
                selected = (r, c) == (row_index, index)
                button.configure(bg=FOCUS if selected else SURFACE, fg=INK if selected else TEXT)

    def focus_key(row_index, index):
        state["focus_row"], state["focus_index"] = row_index, index
        focus_rows[row_index][index][0].focus_set()
        highlight_focus(row_index, index)

    def bind_keyboard(widget):
        widget.bindtags(("AskpassKeys", *widget.bindtags()))

    def insert_text(value):
        if value == "SPACE":
            password.insert(tk.END, " ")
        else:
            password.insert(tk.END, value)

    def erase_last():
        value = password.get()
        if value:
            password.delete(len(value) - 1, tk.END)

    def cancel():
        root.destroy()

    def submit():
        value = password.get()
        if value:
            answer["password"] = value
            root.destroy()

    def control_action(key):
        if key == "SHIFT":
            state["shifted"] = not state["shifted"]
            render_keyboard()
        elif key == "ABC/SYM":
            state["symbols"] = not state["symbols"]
            render_keyboard()
        elif key == "SPACE":
            insert_text("SPACE")
        elif key == "BACKSPACE":
            erase_last()
        elif key == "CLEAR":
            password.delete(0, tk.END)
        elif key == "CANCEL":
            cancel()
        elif key == "OK":
            submit()

    def render_keyboard():
        for child in keyboard.winfo_children():
            child.destroy()
        focus_rows.clear()
        rows = SYMBOL_ROWS if state["symbols"] else ALPHA_ROWS
        for row_index, characters in enumerate(rows):
            row_buttons = []
            for column, character in enumerate(characters):
                shown = character.upper() if state["shifted"] and character.isalpha() else character
                button = tk.Button(
                    keyboard,
                    text=shown,
                    font=font(26, "bold"), relief="flat", borderwidth=0,
                    bg=SURFACE, fg=TEXT,
                    activebackground=ACCENT, activeforeground=INK,
                    command=lambda value=shown: insert_text(value),
                    takefocus=True,
                )
                bind_keyboard(button)
                button.grid(row=row_index, column=column, padx=3, pady=3, sticky="nsew")
                button.bind("<FocusIn>", lambda _event, r=row_index, c=column: focus_key(r, c))
                row_buttons.append((button, column + 0.5))
            focus_rows.append(row_buttons)

        row_index = len(rows)
        control_row = []
        column = 0
        for key, span in zip(CONTROL_KEYS, CONTROL_SPANS):
            label = key.title()
            if key == "ABC/SYM":
                label = "ABC" if state["symbols"] else "SYM"
            elif key == "OK":
                label = "OK"
            button = tk.Button(
                keyboard,
                text=label,
                font=font(17, "bold"), relief="flat", borderwidth=0,
                bg=SURFACE, fg=TEXT,
                activebackground=ACCENT, activeforeground=INK,
                command=lambda value=key: control_action(value),
                takefocus=True,
            )
            bind_keyboard(button)
            button.grid(row=row_index, column=column, columnspan=span, padx=3, pady=3, sticky="nsew")
            button.bind("<FocusIn>", lambda _event, c=len(control_row): focus_key(len(rows), c))
            control_row.append((button, column + span / 2))
            column += span
        focus_rows.append(control_row)
        state["focus_row"] = min(state["focus_row"], len(focus_rows) - 1)
        state["focus_index"] = min(
            state["focus_index"], len(focus_rows[state["focus_row"]]) - 1
        )
        focus_key(state["focus_row"], state["focus_index"])

    def move_focus(event):
        row_index = state["focus_row"]
        index = state["focus_index"]
        row = focus_rows[row_index]
        center = row[index][1]
        if event.keysym in ("Left", "Right"):
            delta = -1 if event.keysym == "Left" else 1
            state["focus_index"] = (index + delta) % len(row)
        else:
            delta = -1 if event.keysym == "Up" else 1
            next_row = (row_index + delta) % len(focus_rows)
            state["focus_row"] = next_row
            state["focus_index"] = min(
                range(len(focus_rows[next_row])),
                key=lambda candidate: abs(focus_rows[next_row][candidate][1] - center),
            )
        focus_key(state["focus_row"], state["focus_index"])
        return "break"

    def handle_key(event):
        if event.keysym in ("Left", "Right", "Up", "Down") and (
            event.widget is not password or event.keysym in ("Up", "Down")
        ):
            return move_focus(event)
        if event.keysym == "Escape":
            cancel()
            return "break"
        if event.widget is password:
            if event.keysym in ("Return", "KP_Enter"):
                submit()
                return "break"
            return None
        if event.keysym == "BackSpace":
            erase_last()
            return "break"
        if event.keysym == "Return" or event.keysym == "KP_Enter":
            row = focus_rows[state["focus_row"]]
            row[state["focus_index"]][0].invoke()
            return "break"
        if event.char and event.char.isprintable() and not event.state & 0xC:
            password.focus_set()
            password.insert(tk.INSERT, event.char)
            return "break"
        return None

    root.bind_class("AskpassKeys", "<KeyPress>", handle_key)
    root.bind_class("AskpassKeys", "<KeyRelease-space>", lambda event: "break" if event.widget is not password else None)
    bind_keyboard(password)
    password.bind("<FocusIn>", lambda _event: highlight_focus(-1, -1))
    root.protocol("WM_DELETE_WINDOW", cancel)
    render_keyboard()
    initial_button = focus_rows[state["focus_row"]][state["focus_index"]][0]
    initial_button.bind("<Map>", lambda event: event.widget.focus_force())
    root.mainloop()
    if answer["password"] is None:
        return 1
    sys.stdout.write(answer["password"] + "\n")
    sys.stdout.flush()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
PYEOF
chmod +x /usr/local/bin/tv-update-askpass

cat > /usr/local/bin/tv-updates << 'PYEOF'
#!/usr/bin/env python3
import os
import pwd
import queue
import re
import signal
import stat
import subprocess
import sys
import threading
import time
import tkinter as tk
from dataclasses import dataclass
from pathlib import Path

sys.path.insert(0, "/usr/local/lib")
from tv_surface import Deck, INK

INSTALLER_PATH = "/usr/local/lib/dietpi-tv-setup/install.sh"
VERSION_PATH = Path("/usr/local/share/dietpi-tv-setup/VERSION")
ASKPASS_PATH = "/usr/local/bin/tv-update-askpass"
SUDO_PATH = "/usr/bin/sudo"
SHELL_PATH = "/bin/bash"
CHECK_TIMEOUT = 45
PROCESS_POLL_INTERVAL = 0.1
PROCESS_TERM_GRACE = 0.5
PROCESS_KILL_GRACE = 0.5
PROCESS_WAIT_TIMEOUT = 0.5
CHANNELS = {
    "stable": ("Stable", ()),
    "pre-release": ("Pre-release", ("--pre-release",)),
    "nightly": ("Nightly", ("--nightly",)),
}
VERSION = r"[0-9]+\.[0-9]+\.[0-9]+(?:[.-][0-9A-Za-z.-]+)?"
TAG = r"[A-Za-z0-9][A-Za-z0-9.-]*"
CHECKSUM = r"[0-9a-f]{64}"


def build_check_command(channel, installer_path=INSTALLER_PATH):
    if channel not in CHANNELS:
        raise ValueError(f"Unsupported update channel: {channel}")
    return [SHELL_PATH, installer_path, "--check-update", "--check-details", *CHANNELS[channel][1]]


@dataclass(frozen=True)
class CheckedRelease:
    tag: str
    version: str
    checksum: str

    def arguments(self):
        if not (
            re.fullmatch(TAG, self.tag)
            and re.fullmatch(VERSION, self.version)
            and re.fullmatch(CHECKSUM, self.checksum)
        ):
            raise ValueError("Invalid checked release identity. Check the channel again.")
        return [
            f"--checked-tag={self.tag}",
            f"--checked-version={self.version}",
            f"--checked-checksum={self.checksum}",
        ]


@dataclass(frozen=True)
class CheckResult:
    status: str
    installed: str
    version: str = ""
    release: CheckedRelease | None = None


def parse_check(output):
    fields = output.split("\t")
    if len(fields) >= 2:
        status, installed, *details = fields
        if installed == "unknown" or re.fullmatch(VERSION, installed):
            if status == "unavailable" and not details:
                return CheckResult(status, installed)
            if status == "current" and details == [installed] and installed != "unknown":
                return CheckResult(status, installed, installed)
            if status == "available" and len(details) == 3:
                version, tag, checksum = details
                if installed != version:
                    release = CheckedRelease(tag, version, checksum)
                    release.arguments()
                    return CheckResult(status, installed, version, release)
    raise ValueError("The installer did not return a valid update check result.")


def installed_version():
    try:
        version = VERSION_PATH.read_text().strip()
    except (OSError, UnicodeError):
        return "unknown"
    return version if re.fullmatch(VERSION, version) else "unknown"


def current_session_username():
    if os.geteuid() == 0:
        return None
    try:
        account = pwd.getpwuid(os.getuid())
    except KeyError:
        return None
    if account.pw_uid == 0 or not re.fullmatch(r"[A-Za-z0-9_.-]+", account.pw_name):
        return None
    if account.pw_name.startswith("-"):
        return None
    return account.pw_name


def is_root_managed_file(path, executable=False):
    candidate = Path(path)
    try:
        if not candidate.is_absolute() or candidate.is_symlink():
            return False
        file_stat = os.lstat(candidate)
        if (
            not stat.S_ISREG(file_stat.st_mode)
            or file_stat.st_uid != 0
            or file_stat.st_mode & 0o022
        ):
            return False
        if executable and not os.access(candidate, os.X_OK):
            return False

        directory = candidate.parent
        while True:
            directory_stat = os.lstat(directory)
            if (
                not stat.S_ISDIR(directory_stat.st_mode)
                or directory_stat.st_uid != 0
                or directory_stat.st_mode & 0o022
            ):
                return False
            parent = directory.parent
            if parent == directory:
                break
            directory = parent
        return True
    except OSError:
        return False


def build_apply_command(
    channel,
    session_user,
    release,
    installer_path=INSTALLER_PATH,
    sudo_path=SUDO_PATH,
):
    if channel not in CHANNELS:
        raise ValueError(f"Unsupported update channel: {channel}")
    if not re.fullmatch(r"[A-Za-z0-9_.-]+", session_user or "") or session_user.startswith("-"):
        raise ValueError("A valid existing TV session account is required")
    if not isinstance(release, CheckedRelease):
        raise ValueError("Check the channel before applying an update.")
    return [
        sudo_path,
        "-A",
        "--",
        SHELL_PATH,
        installer_path,
        "--update",
        "--in-app-update",
        f"--session-user={session_user}",
        *CHANNELS[channel][1],
        *release.arguments(),
    ]


def signal_process_group(process_group_id, signal_number):
    try:
        os.killpg(process_group_id, signal_number)
    except OSError:
        pass


def process_group_exists(process_group_id):
    try:
        os.killpg(process_group_id, 0)
    except ProcessLookupError:
        return False
    except PermissionError:
        return True
    return True


def wait_for_process_group_exit(process, timeout):
    deadline = time.monotonic() + timeout
    while process_group_exists(process.pid):
        process.poll()
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            return
        time.sleep(min(PROCESS_POLL_INTERVAL, remaining))


def terminate_process_group(process):
    process_group_id = process.pid
    signal_process_group(process_group_id, signal.SIGTERM)
    wait_for_process_group_exit(process, PROCESS_TERM_GRACE)
    if process_group_exists(process_group_id):
        signal_process_group(process_group_id, signal.SIGKILL)
        wait_for_process_group_exit(process, PROCESS_KILL_GRACE)
    try:
        process.wait(timeout=PROCESS_WAIT_TIMEOUT)
    except subprocess.TimeoutExpired:
        signal_process_group(process_group_id, signal.SIGKILL)
        try:
            process.wait(timeout=PROCESS_WAIT_TIMEOUT)
        except subprocess.TimeoutExpired:
            pass


class UpdateCheckTask:
    def __init__(self, channel, installer_path=INSTALLER_PATH):
        self.channel = channel
        self.installer_path = installer_path
        self.cancelled = threading.Event()
        self.lock = threading.Lock()
        self.process = None

    def cancel(self):
        self.cancelled.set()
        with self.lock:
            process = self.process
        if process is not None:
            signal_process_group(process.pid, signal.SIGTERM)

    def run(self):
        command = build_check_command(self.channel, self.installer_path)
        if not os.path.isfile(self.installer_path):
            return False, f"The canonical installer was not found at {self.installer_path}."
        if self.cancelled.is_set():
            return False, "The update check was canceled."

        process = None
        try:
            with self.lock:
                if self.cancelled.is_set():
                    return False, "The update check was canceled."
                process = subprocess.Popen(
                    command,
                    stdout=subprocess.PIPE,
                    stderr=subprocess.PIPE,
                    text=True,
                    shell=False,
                    start_new_session=True,
                )
                self.process = process

            deadline = time.monotonic() + CHECK_TIMEOUT
            while True:
                if self.cancelled.is_set():
                    terminate_process_group(process)
                    return False, "The update check was canceled."
                remaining = deadline - time.monotonic()
                if remaining <= 0:
                    terminate_process_group(process)
                    return False, f"The update check timed out after {CHECK_TIMEOUT} seconds. Try again later."
                try:
                    output, error_output = process.communicate(
                        timeout=min(PROCESS_POLL_INTERVAL, remaining)
                    )
                    break
                except subprocess.TimeoutExpired:
                    continue

            if self.cancelled.is_set():
                terminate_process_group(process)
                return False, "The update check was canceled."
            output = (output or "").strip()
            error_output = (error_output or "").strip()
            if process.returncode != 0:
                details = "\n".join(part for part in (output, error_output) if part)
                return False, details or f"The update check failed (exit code {process.returncode})."
            return True, output or error_output or "The update check completed without a result message."
        except OSError as error:
            if process is not None:
                terminate_process_group(process)
            return False, f"Could not run the update check: {error}"
        finally:
            if process is not None:
                for stream in (process.stdout, process.stderr):
                    if stream is not None and not stream.closed:
                        stream.close()
                with self.lock:
                    if self.process is process:
                        self.process = None


def run_update_check(channel, installer_path=INSTALLER_PATH):
    return UpdateCheckTask(channel, installer_path).run()


class UpdateApplyTask:
    def __init__(
        self,
        channel,
        session_user,
        release,
        output_queue=None,
        installer_path=INSTALLER_PATH,
        askpass_path=ASKPASS_PATH,
        sudo_path=SUDO_PATH,
    ):
        self.channel = channel
        self.session_user = session_user
        self.release = release
        self.output_queue = output_queue or queue.Queue()
        self.installer_path = installer_path
        self.askpass_path = askpass_path
        self.sudo_path = sudo_path

    def run(self):
        if self.session_user != current_session_username():
            return False, "Refusing privileged update for an account other than the current TV session."
        try:
            command = build_apply_command(
                self.channel,
                self.session_user,
                self.release,
                self.installer_path,
                self.sudo_path,
            )
        except ValueError as error:
            return False, str(error)

        for path, executable in (
            (self.installer_path, False),
            (self.askpass_path, True),
            (self.sudo_path, True),
        ):
            if not is_root_managed_file(path, executable=executable):
                return False, f"Refusing privileged update: {path} is missing or not root-managed."

        environment = os.environ.copy()
        environment["SUDO_ASKPASS"] = self.askpass_path
        try:
            process = subprocess.Popen(
                command,
                stdout=subprocess.PIPE,
                stderr=subprocess.STDOUT,
                text=True,
                errors="replace",
                shell=False,
                start_new_session=True,
                bufsize=1,
                env=environment,
            )
            recent_output = []
            last_error = ""
            restart_guidance = ""
            if process.stdout is not None:
                for line in process.stdout:
                    line = re.sub(r"\x1b\[[0-?]*[ -/]*[@-~]", "", line).strip()
                    if line:
                        self.output_queue.put(("output", line))
                        recent_output.append(line)
                        recent_output = recent_output[-2:]
                        if line.startswith("[ERR]"):
                            last_error = line.removeprefix("[ERR]").strip()
                        if line.startswith("[OK]") and "Setup complete!" in line:
                            restart_guidance = line.split("Setup complete!", 1)[1].strip()
                process.stdout.close()
            return_code = process.wait()
        except OSError as error:
            return False, f"Could not start the authenticated update: {error}"

        if return_code == 0:
            return True, restart_guidance or "Setup update completed."
        details = last_error or " ".join(recent_output)
        suffix = f"\n\n{details[:230]}" if details else ""
        return False, f"Setup update failed (exit code {return_code}).{suffix}"


class UpdateScreen(tk.Tk):
    def __init__(self):
        super().__init__()
        self.title("TV Setup Updates")
        self.configure(bg=INK)
        self.attributes("-fullscreen", True)
        for key in ("Escape", "BackSpace", "Alt-F4"):
            self.bind(f"<{key}>", self.close)
        for key, step in (("Up", -1), ("Left", -1), ("Down", 1), ("Right", 1)):
            self.bind(f"<{key}>", lambda _event, delta=step: self.move_focus(delta))
        for key in ("Return", "KP_Enter"):
            self.bind(f"<{key}>", self.activate)
        self.bind("<Map>", self.focus_on_map)
        self.protocol("WM_DELETE_WINDOW", self.close)

        self.deck = Deck(self, "Setup updates")
        self.rows = []
        self.focus_index = 0
        self.installed = installed_version()
        self.channel = None
        self.result = None
        self.heading = "Choose a release channel"
        self.detail = "Stable is the default. Pre-release and Nightly are optional test builds; each must be checked and confirmed separately."
        self.confirming = False
        self.closing = False
        self.check_task = None
        self.check_thread = None
        self.applying = False
        self.apply_queue = queue.Queue()
        self.result_queue = queue.Queue()
        self.session_user = current_session_username()
        self.render()

    def focus_on_map(self, event):
        if event.widget is self:
            self.after_idle(self.focus_force)

    def render(self):
        heading, detail = self.heading, self.detail
        hint = "↑ ↓ ← →   Browse      OK   Select      Back   Close"
        installed = self.installed if self.installed != "unknown" else "Not recorded"
        if self.confirming:
            title = CHANNELS[self.channel][0]
            release = self.result.release
            heading = "Run the full setup installer?"
            detail = (
                "Setup can change system packages, apps and files in the TV account’s home. "
                "It preserves the TV account and TTY1 autostart. "
                "There is no general rollback, and setup cannot be canceled once it starts."
            )
            self.rows = [
                ("cancel", "Cancel", "Return to updates"),
                ("install", "Apply update", f"{title}  ·  {release.version}"),
            ]
            hint = "↑ ↓ ← →   Choose      OK   Select      Back   Cancel"
        elif self.applying or self.check_task is not None:
            title = CHANNELS[self.channel][0]
            version = self.result.version if self.result else "Checking…"
            self.rows = [("busy", title, version)]
            hint = "Keep the device powered on" if self.applying else "Back   Cancel check and close"
        else:
            self.rows = []
            for channel, (title, _) in CHANNELS.items():
                value = "Check" if channel == "stable" else "Opt-in · Check"
                if self.channel == channel and self.result:
                    value = self.result.version or "No release"
                self.rows.append((channel, title, value))
            if self.can_apply_update():
                self.rows.append(("confirm", "Review update", "Administrator access"))
            self.rows.append(("close", "Back", "Close updates"))
        detail = f"Installed: {installed}\n\n{detail}"
        self.deck.show([row[1:] for row in self.rows], self.focus_index, heading, detail, hint)

    def move_focus(self, delta):
        if not (self.check_task or self.applying or self.closing):
            self.focus_index = (self.focus_index + delta) % len(self.rows)
            self.render()
        return "break"

    def activate(self, _event=None):
        if self.check_task or self.applying or self.closing:
            return "break"
        action = self.rows[self.focus_index][0]
        if action in CHANNELS:
            self.start_check(action)
        elif action == "confirm":
            self.confirm_apply()
        elif action == "install":
            self.start_apply()
        elif action in ("cancel", "close"):
            self.close()
        return "break"

    def can_apply_update(self):
        return bool(self.session_user and self.result and self.result.release)

    def start_check(self, channel):
        if self.check_task or self.applying or self.closing:
            return
        self.channel = channel
        self.result = None
        self.focus_index = 0
        self.heading = f"Checking {CHANNELS[channel][0]}…"
        self.detail = f"Looking up the release and its installer checksum. This can take up to {CHECK_TIMEOUT} seconds."
        task = UpdateCheckTask(channel)
        self.check_task = task
        self.check_thread = threading.Thread(
            target=self.check_worker, args=(task,), daemon=True
        )
        self.check_thread.start()
        self.render()
        self.after(100, self.poll_result)

    def check_worker(self, task):
        result = None
        try:
            success, message = task.run()
            if success:
                result = parse_check(message)
        except Exception as error:
            message = str(error)
        self.result_queue.put((result, message))

    def poll_result(self):
        if self.closing:
            return
        try:
            result, message = self.result_queue.get_nowait()
        except queue.Empty:
            self.after(100, self.poll_result)
            return
        self.check_task = None
        self.check_thread = None
        self.show_result(result, message)

    def show_result(self, result, message):
        title = CHANNELS[self.channel][0]
        self.result = result
        self.focus_index = list(CHANNELS).index(self.channel)
        if result is None:
            self.heading = f"{title} check failed"
            self.detail = message.removeprefix("[ERR]").strip()[-230:]
        else:
            self.installed = result.installed
            if result.status == "unavailable":
                self.heading = f"No {title.lower()} release available"
                self.detail = (
                    "No stable release is published. You can explicitly check Pre-release or Nightly instead."
                    if self.channel == "stable" else "Choose another channel or check again later."
                )
            elif result.status == "current":
                self.heading = "Already up to date"
                self.detail = f"This TV already has the {title.lower()} version. No update is needed."
            else:
                self.heading = f"{title} update available"
                self.detail = (
                    "Review the checked version before applying. An administrator password may be required."
                    if self.session_user else "Applying requires a valid non-root TV session account."
                )
        self.render()

    def confirm_apply(self):
        if self.can_apply_update():
            self.confirming = True
            self.focus_index = 0
            self.render()

    def start_apply(self):
        if self.applying or not self.confirming or not self.can_apply_update():
            return
        self.confirming = False
        self.applying = True
        self.focus_index = 0
        self.heading = "Authorizing update…"
        self.detail = "Enter your administrator password if prompted. You can cancel from the password dialog."
        self.render()
        task = UpdateApplyTask(
            self.channel, self.session_user, self.result.release, self.apply_queue
        )
        threading.Thread(target=self.apply_worker, args=(task,), daemon=True).start()
        self.after(100, self.poll_apply)

    def apply_worker(self, task):
        try:
            success, message = task.run()
        except Exception as error:
            success, message = False, f"The setup update failed: {error}"
        self.apply_queue.put(("result", success, message))

    def poll_apply(self):
        if self.closing:
            return
        newest_output = None
        completed = None
        while True:
            try:
                item = self.apply_queue.get_nowait()
            except queue.Empty:
                break
            if item[0] == "output":
                newest_output = item[1]
            else:
                completed = item[1:]
        if completed is not None:
            success, message = completed
            self.applying = False
            self.result = None
            self.installed = installed_version()
            self.focus_index = len(CHANNELS) if success else list(CHANNELS).index(self.channel)
            self.heading = "Update complete" if success else "Update did not complete"
            self.detail = message
            self.render()
            return
        if newest_output:
            self.heading = "Applying update…"
            self.detail = newest_output[:200]
            self.render()
        self.after(100, self.poll_apply)

    def close(self, _event=None):
        if self.applying:
            self.detail = "Wait for the update to finish before leaving this screen."
            self.render()
            return "break"
        if self.confirming:
            self.confirming = False
            self.focus_index = len(CHANNELS)
            self.render()
            return "break"
        if not self.closing:
            self.closing = True
            if self.check_task is not None:
                self.check_task.cancel()
                self.wait_for_check_cleanup()
            else:
                self.destroy()
        return "break"

    def wait_for_check_cleanup(self):
        thread = self.check_thread
        if thread is not None and thread.is_alive():
            self.after(50, self.wait_for_check_cleanup)
            return
        self.check_task = None
        self.check_thread = None
        self.destroy()


if __name__ == "__main__":
    UpdateScreen().mainloop()
PYEOF
chmod +x /usr/local/bin/tv-updates
