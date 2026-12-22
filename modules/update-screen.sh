# --- Fullscreen update checker and authenticated apply screen ---
log "Installing update screen and graphical sudo askpass..."
cat > /usr/local/bin/tv-update-askpass << 'PYEOF'
#!/usr/bin/env python3
import sys
import tkinter as tk


ALPHA_ROWS = ("1234567890", "qwertyuiop", "asdfghjkl", "zxcvbnm-_.")
SYMBOL_ROWS = ("!@#$%^&*()", "`~[]{}\\|", ";:'\"<>,./?", "&-=+%")
CONTROL_KEYS = ("SHIFT", "ABC/SYM", "SPACE", "BACKSPACE", "CLEAR", "CANCEL", "OK")
CONTROL_SPANS = (1, 1, 2, 2, 1, 1, 2)


def main():
    answer = {"password": None}
    state = {"symbols": False, "shifted": False, "focus_row": 0, "focus_index": 0}
    root = tk.Tk()
    root.title("Administrator authentication")
    root.configure(bg="#111116")
    root.resizable(False, False)
    width, height = 980, 660
    root.update_idletasks()
    x = max(0, (root.winfo_screenwidth() - width) // 2)
    y = max(0, (root.winfo_screenheight() - height) // 2)
    root.geometry(f"{width}x{height}+{x}+{y}")
    root.attributes("-topmost", True)

    tk.Label(
        root,
        text="Administrator password",
        font=("DejaVu Sans", 24, "bold"),
        fg="#F4F1EA",
        bg="#111116",
    ).pack(pady=(22, 6))
    tk.Label(
        root,
        text="Use arrows + OK with the remote, or type on a keyboard. Password input is hidden.",
        font=("DejaVu Sans", 13),
        fg="#A8A298",
        bg="#111116",
    ).pack(pady=(0, 14))
    password = tk.Entry(root, show="*", font=("DejaVu Sans", 20), width=38)
    password.pack(padx=32, pady=(0, 16), ipady=8)
    keyboard = tk.Frame(root, bg="#111116")
    keyboard.pack(padx=20, pady=(0, 16))
    focus_rows = []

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
                    font=("DejaVu Sans", 16, "bold"),
                    width=5,
                    height=2,
                    command=lambda value=shown: insert_text(value),
                    takefocus=True,
                )
                button.grid(row=row_index, column=column, padx=3, pady=3, sticky="nsew")
                row_buttons.append((button, column + 0.5))
            focus_rows.append(row_buttons)

        row_index = len(rows)
        control_row = []
        column = 0
        for key, span in zip(CONTROL_KEYS, CONTROL_SPANS):
            label = "ABC" if key == "ABC/SYM" and state["symbols"] else "SYM" if key == "ABC/SYM" else key.title()
            button = tk.Button(
                keyboard,
                text=label,
                font=("DejaVu Sans", 12, "bold"),
                width=max(5, span * 5),
                height=2,
                command=lambda value=key: control_action(value),
                takefocus=True,
            )
            button.grid(row=row_index, column=column, columnspan=span, padx=3, pady=3, sticky="nsew")
            control_row.append((button, column + span / 2))
            column += span
        focus_rows.append(control_row)
        state["focus_row"] = min(state["focus_row"], len(focus_rows) - 1)
        state["focus_index"] = min(
            state["focus_index"], len(focus_rows[state["focus_row"]]) - 1
        )
        focus_rows[state["focus_row"]][state["focus_index"]][0].focus_set()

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
        focus_rows[state["focus_row"]][state["focus_index"]][0].focus_set()
        return "break"

    def handle_key(event):
        if event.widget is password:
            if event.keysym in ("Return", "KP_Enter"):
                submit()
                return "break"
            if event.keysym == "Escape":
                cancel()
                return "break"
            return None
        if event.keysym in ("Left", "Right", "Up", "Down"):
            return move_focus(event)
        if event.keysym == "Escape":
            cancel()
            return "break"
        if event.keysym == "BackSpace":
            erase_last()
            return "break"
        if event.keysym == "Return" or event.keysym == "KP_Enter":
            row = focus_rows[state["focus_row"]]
            row[state["focus_index"]][0].invoke()
            return "break"
        if event.char and event.char.isprintable():
            insert_text(event.char)
            return "break"
        return None

    root.bind_all("<KeyPress>", handle_key)
    root.protocol("WM_DELETE_WINDOW", cancel)
    render_keyboard()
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
from pathlib import Path

sys.path.insert(0, "/usr/local/lib")
from tv_ui import (
    AMBER,
    BG_CANVAS,
    BG_CARD,
    BG_ELEVATED,
    BG_FOCUS,
    BORDER_SUB,
    CORAL,
    IVORY,
    MINT,
    PillBadge,
    RoundedCard,
    STONE,
)

INSTALLER_PATH = "/usr/local/lib/dietpi-tv-setup/install.sh"
ASKPASS_PATH = "/usr/local/bin/tv-update-askpass"
SUDO_PATH = "/usr/bin/sudo"
SHELL_PATH = "/bin/bash"
CHECK_TIMEOUT = 45
PROCESS_POLL_INTERVAL = 0.1
PROCESS_TERM_GRACE = 0.5
PROCESS_KILL_GRACE = 0.5
PROCESS_WAIT_TIMEOUT = 0.5
CHANNELS = ("stable", "pre-release")
CHANNEL_TITLES = {
    "stable": "Stable releases",
    "pre-release": "Pre-releases",
}


def build_check_command(channel, installer_path=INSTALLER_PATH):
    if channel not in CHANNELS:
        raise ValueError(f"Unsupported update channel: {channel}")
    command = ["bash", installer_path, "--check-update"]
    if channel == "pre-release":
        command.append("--pre-release")
    return command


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
    installer_path=INSTALLER_PATH,
    sudo_path=SUDO_PATH,
):
    if channel not in CHANNELS:
        raise ValueError(f"Unsupported update channel: {channel}")
    if not re.fullmatch(r"[A-Za-z0-9_.-]+", session_user or "") or session_user.startswith("-"):
        raise ValueError("A valid existing TV session account is required")
    command = [
        sudo_path,
        "-A",
        "--",
        SHELL_PATH,
        installer_path,
        "--update",
        "--in-app-update",
        f"--session-user={session_user}",
    ]
    if channel == "pre-release":
        command.append("--pre-release")
    return command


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
        output_queue=None,
        installer_path=INSTALLER_PATH,
        askpass_path=ASKPASS_PATH,
        sudo_path=SUDO_PATH,
    ):
        self.channel = channel
        self.session_user = session_user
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
            if process.stdout is not None:
                for line in process.stdout:
                    line = re.sub(r"\x1b\[[0-9;]*m", "", line).rstrip()
                    if line:
                        self.output_queue.put(("output", line))
                        recent_output.append(line)
                        recent_output = recent_output[-4:]
                process.stdout.close()
            return_code = process.wait()
        except OSError as error:
            return False, f"Could not start the authenticated update: {error}"

        if return_code == 0:
            return True, "Setup update completed. Follow any restart guidance shown above."
        details = "\n".join(recent_output)
        suffix = f"\n{details}" if details else ""
        return False, f"Setup update failed (exit code {return_code}).{suffix}"


class UpdateScreen(tk.Tk):
    def __init__(self):
        super().__init__()
        self.title("TV Setup Updates")
        self.configure(bg=BG_CANVAS)
        self.attributes("-fullscreen", True)
        self.bind("<Escape>", lambda _event: self.close())
        self.bind("<BackSpace>", lambda _event: self.close())
        self.bind("<Alt-F4>", lambda _event: self.close())
        self.bind("<Up>", self.move_focus_up)
        self.bind("<Down>", self.move_focus_down)
        self.bind("<Left>", self.select_stable)
        self.bind("<Right>", self.select_prerelease)
        self.bind("<Return>", self.activate)
        self.bind("<KP_Enter>", self.activate)
        self.protocol("WM_DELETE_WINDOW", self.close)

        self.selected_channel = "stable"
        self.focus_index = 0
        self.checking = False
        self.closing = False
        self.check_task = None
        self.check_thread = None
        self.apply_thread = None
        self.applying = False
        self.apply_queue = queue.Queue()
        self.result_queue = queue.Queue()
        self.last_check_channel = None
        self.last_check_success = False
        self.session_user = current_session_username()
        self.option_rows = []

        header = tk.Frame(self, bg=BG_CANVAS)
        header.pack(fill="x", padx=56, pady=(34, 12))
        title_block = tk.Frame(header, bg=BG_CANVAS)
        title_block.pack(side="left")
        tk.Label(
            title_block,
            text="SYSTEM MAINTENANCE",
            font=("DejaVu Sans", 13, "bold"),
            fg=AMBER,
            bg=BG_CANVAS,
        ).pack(anchor="w")
        tk.Label(
            title_block,
            text="Setup updates",
            font=("DejaVu Sans", 30, "bold"),
            fg=IVORY,
            bg=BG_CANVAS,
        ).pack(anchor="w")
        self.status_badge = PillBadge(
            header, text="CHECK + APPLY", fg=MINT, bg=BG_CARD, border=BORDER_SUB
        )
        self.status_badge.pack(side="right")

        workspace = tk.Frame(self, bg=BG_CANVAS)
        workspace.pack(fill="both", expand=True, padx=120, pady=(0, 12))
        card = RoundedCard(
            workspace,
            radius=24,
            bg_color=BG_CARD,
            border_color=BORDER_SUB,
            pad_x=42,
            pad_y=34,
        )
        card.pack(fill="both", expand=True)
        content = card.inner

        tk.Label(
            content,
            text="Check and apply setup updates",
            font=("DejaVu Sans", 23, "bold"),
            fg=IVORY,
            bg=BG_CARD,
        ).pack(anchor="w")
        tk.Label(
            content,
            text="Check a channel before applying. Apply uses sudo and requests credentials when needed; it runs the full setup installer, not a package-only update. It can modify system packages, configuration, applications, and the TV user's home; there is no general rollback.",
            font=("DejaVu Sans", 14),
            fg=STONE,
            bg=BG_CARD,
            wraplength=1000,
            justify="left",
        ).pack(anchor="w", pady=(6, 20))

        self.add_option_row(
            content,
            "stable",
            "Stable releases",
            "Check the latest stable release.",
        )
        self.add_option_row(
            content,
            "pre-release",
            "Pre-releases",
            "Include prereleases, including the nightly channel when available.",
        )
        self.add_option_row(
            content,
            "check",
            "Check selected channel",
            "Run a read-only check using the installed canonical setup script.",
        )
        self.add_option_row(
            content,
            "apply",
            "Apply checked update",
            f"Requires sudo authorization; a password dialog appears if sudo needs credentials. The TV account {self.session_user or '(unavailable)'} is preserved; existing TTY1 autostart settings are left unchanged.",
        )

        self.result_label = tk.Label(
            content,
            text="Select a channel and check it before applying. Applying cannot be canceled once provisioning starts.",
            font=("DejaVu Sans", 15),
            fg=STONE,
            bg=BG_ELEVATED,
            padx=22,
            pady=18,
            anchor="w",
            justify="left",
            wraplength=1000,
        )
        self.result_label.pack(fill="x", pady=(18, 0))

        tk.Label(
            self,
            text="↑ / ↓ Navigate   •   ← Stable   •   → Pre-release   •   OK Select / Check / Apply   •   Back / Esc Close",
            font=("DejaVu Sans", 12, "bold"),
            fg=STONE,
            bg=BG_CANVAS,
        ).pack(fill="x", padx=56, pady=(4, 24))

        self.refresh_rows()
        self.focus_force()

    def add_option_row(self, parent, key, title, description):
        row = tk.Frame(
            parent,
            bg=BG_CARD,
            padx=20,
            pady=13,
            highlightthickness=2,
            highlightbackground=BORDER_SUB,
        )
        row.pack(fill="x", pady=6)
        marker = tk.Label(
            row,
            text="●",
            font=("DejaVu Sans", 18, "bold"),
            fg=STONE,
            bg=BG_CARD,
            width=2,
        )
        marker.pack(side="left", padx=(0, 12))
        text_block = tk.Frame(row, bg=BG_CARD)
        text_block.pack(side="left", fill="x", expand=True)
        title_label = tk.Label(
            text_block,
            text=title,
            font=("DejaVu Sans", 17, "bold"),
            fg=IVORY,
            bg=BG_CARD,
        )
        title_label.pack(anchor="w")
        description_label = tk.Label(
            text_block,
            text=description,
            font=("DejaVu Sans", 12),
            fg=STONE,
            bg=BG_CARD,
        )
        description_label.pack(anchor="w", pady=(2, 0))
        self.option_rows.append((key, row, marker, text_block, title_label, description_label))

    def refresh_rows(self):
        for index, (key, row, marker, text_block, title_label, description_label) in enumerate(self.option_rows):
            selected = key == self.selected_channel
            focused = index == self.focus_index
            background = BG_FOCUS if selected else (BG_ELEVATED if key in ("check", "apply") else BG_CARD)
            border = AMBER if focused else BORDER_SUB
            row.configure(bg=background, highlightbackground=border)
            marker.configure(bg=background, fg=AMBER if selected or key == "apply" and self.can_apply_update() else STONE)
            text_block.configure(bg=background)
            title_color = AMBER if focused and key in ("check", "apply") else IVORY
            if key == "apply" and not self.can_apply_update():
                title_color = STONE
            title_label.configure(bg=background, fg=title_color)
            description_label.configure(bg=background)

    def move_focus_up(self, _event=None):
        if self.checking or self.applying:
            return "break"
        self.focus_index = (self.focus_index - 1) % len(self.option_rows)
        self.refresh_rows()
        return "break"

    def move_focus_down(self, _event=None):
        if self.checking or self.applying:
            return "break"
        self.focus_index = (self.focus_index + 1) % len(self.option_rows)
        self.refresh_rows()
        return "break"

    def select_stable(self, _event=None):
        if self.checking or self.applying:
            return "break"
        self.selected_channel = "stable"
        self.focus_index = 0
        self.refresh_rows()
        return "break"

    def select_prerelease(self, _event=None):
        if self.checking or self.applying:
            return "break"
        self.selected_channel = "pre-release"
        self.focus_index = 1
        self.refresh_rows()
        return "break"

    def activate(self, _event=None):
        if self.checking or self.applying:
            return "break"
        key = self.option_rows[self.focus_index][0]
        if key == "check":
            self.start_check()
        elif key == "apply":
            self.confirm_apply()
        else:
            self.selected_channel = key
            self.refresh_rows()
        return "break"

    def can_apply_update(self):
        return bool(
            self.session_user
            and self.last_check_success
            and self.last_check_channel == self.selected_channel
        )

    def start_check(self):
        if self.checking or self.applying:
            return
        channel = self.selected_channel
        self.last_check_success = False
        self.last_check_channel = None
        self.checking = True
        self.status_badge.set_badge("CHECKING", fg=AMBER, bg=BG_CARD, border=AMBER)
        self.result_label.configure(
            text=f"Checking {CHANNEL_TITLES[channel].lower()}… This can take up to {CHECK_TIMEOUT} seconds.",
            fg=STONE,
        )
        task = UpdateCheckTask(channel)
        self.check_task = task
        worker = threading.Thread(
            target=self.check_worker, args=(channel, task), daemon=True
        )
        self.check_thread = worker
        worker.start()
        self.refresh_rows()
        self.after(100, self.poll_result)

    def check_worker(self, channel, task):
        try:
            success, message = task.run()
        except Exception as error:
            success, message = False, f"The update check failed: {error}"
        self.result_queue.put((channel, success, message))

    def poll_result(self):
        if self.closing:
            return
        try:
            channel, success, message = self.result_queue.get_nowait()
        except queue.Empty:
            self.after(100, self.poll_result)
            return
        self.checking = False
        self.check_task = None
        self.check_thread = None
        self.show_result(channel, success, message)
        self.refresh_rows()

    def show_result(self, channel, success, message):
        self.last_check_channel = channel
        self.last_check_success = success
        channel_title = CHANNEL_TITLES[channel]
        labelled_message = f"{channel_title} check:\n{message}"
        if success:
            badge = f"{channel.upper()} CHECK COMPLETE"
            self.status_badge.set_badge(badge, fg=MINT, bg=BG_CARD, border=BORDER_SUB)
            self.result_label.configure(text=labelled_message, fg=MINT)
        else:
            badge = f"{channel.upper()} CHECK FAILED"
            self.status_badge.set_badge(badge, fg=CORAL, bg=BG_CARD, border=CORAL)
            self.result_label.configure(text=labelled_message, fg=CORAL)

    def confirm_apply(self):
        if not self.session_user:
            self.result_label.configure(
                text="Apply is unavailable because this screen is not running as a valid non-root TV session account.",
                fg=CORAL,
            )
            return
        if not self.can_apply_update():
            self.result_label.configure(
                text="Run a successful check for the selected channel before applying.",
                fg=CORAL,
            )
            return
        from tkinter import messagebox

        confirmed = messagebox.askyesno(
            "Apply full setup update?",
            f"This downloads and runs the full root provisioning installer. It can change system packages, configuration, applications, and files in the home directory of {self.session_user}. There is no general rollback, and provisioning cannot be safely canceled mid-run.\n\nThe TV account '{self.session_user}' will be used and existing TTY1 autostart settings will be left unchanged. The release will be checked again before download.\n\nContinue?",
            icon="warning",
            default=messagebox.NO,
            parent=self,
        )
        if confirmed:
            self.start_apply()

    def start_apply(self):
        if self.applying or not self.can_apply_update():
            return
        channel = self.selected_channel
        self.applying = True
        self.status_badge.set_badge("APPLYING", fg=AMBER, bg=BG_CARD, border=AMBER)
        self.result_label.configure(
            text=f"Applying {CHANNEL_TITLES[channel].lower()}… Authenticate if prompted. Keep the device powered on; this operation cannot be canceled.",
            fg=AMBER,
        )
        self.refresh_rows()
        task = UpdateApplyTask(channel, self.session_user, self.apply_queue)
        worker = threading.Thread(
            target=self.apply_worker, args=(task,), daemon=True
        )
        self.apply_thread = worker
        worker.start()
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
        if newest_output:
            self.result_label.configure(
                text=f"Applying {CHANNEL_TITLES[self.selected_channel].lower()}…\n{newest_output[-240:]}",
                fg=AMBER,
            )
        if completed is not None:
            success, message = completed
            self.applying = False
            self.apply_thread = None
            if success:
                self.status_badge.set_badge("UPDATE COMPLETE", fg=MINT, bg=BG_CARD, border=BORDER_SUB)
                self.result_label.configure(text=message, fg=MINT)
            else:
                self.status_badge.set_badge("UPDATE FAILED", fg=CORAL, bg=BG_CARD, border=CORAL)
                self.result_label.configure(text=message, fg=CORAL)
            self.refresh_rows()
            return
        self.after(100, self.poll_apply)

    def close(self):
        if self.applying:
            self.result_label.configure(
                text="The full setup update is still running. It cannot be safely canceled; wait for completion before leaving this screen.",
                fg=AMBER,
            )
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
