# --- App store screen and fixed privileged app installer ---
log "Installing curated app store..."
cat > /usr/local/sbin/tv-app-store-admin << 'PYEOF'
#!/usr/bin/env python3
import json
import os
import shutil
import subprocess
import sys

FLADDER_ID = "nl.jknaapen.fladder"
APP_IDS = ("fladder", "youtube", "limusic", "bluetooth")


def is_installed(app_id):
    if app_id == "fladder":
        return subprocess.run(
            ["/usr/bin/flatpak", "info", "--system", FLADDER_ID],
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            check=False,
        ).returncode == 0
    if app_id == "youtube":
        return any(shutil.which(name) for name in ("chromium", "chromium-browser"))
    if app_id == "bluetooth":
        packages = ("bluez", "libspa-0.2-bluetooth", "blueman")
        packages_installed = all(
            subprocess.run(
                ["/usr/bin/dpkg-query", "-W", "-f=${db:Status-Status}", package],
                stdout=subprocess.PIPE,
                stderr=subprocess.DEVNULL,
                text=True,
                check=False,
                timeout=10,
            ).stdout.strip() == "installed"
            for package in packages
        )
        if not packages_installed:
            return False
        return all(
            subprocess.run(
                ["/usr/bin/systemctl", action, "--quiet", "bluetooth.service"],
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
                check=False,
                timeout=10,
            ).returncode == 0
            for action in ("is-enabled", "is-active")
        )
    if app_id == "limusic" and os.path.isfile("/usr/bin/snap"):
        try:
            return subprocess.run(
                ["/usr/bin/snap", "list", "limusic"],
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
                check=False,
                timeout=15,
            ).returncode == 0
        except (OSError, subprocess.TimeoutExpired):
            return False
    return False


def installed_apps():
    return {app_id: is_installed(app_id) for app_id in APP_IDS}


def run(command):
    print("$ " + " ".join(command), flush=True)
    environment = os.environ.copy()
    if command[0] == "/usr/bin/apt-get":
        environment["DEBIAN_FRONTEND"] = "noninteractive"
    return subprocess.run(command, env=environment, check=False).returncode == 0


def install_app(app_id):
    if app_id == "fladder":
        commands = (
            ["/usr/bin/flatpak", "remote-add", "--system", "--if-not-exists", "flathub", "https://flathub.org/repo/flathub.flatpakrepo"],
            ["/usr/bin/flatpak", "install", "--system", "--assumeyes", "flathub", FLADDER_ID],
        )
    elif app_id == "youtube":
        commands = (
            ["/usr/bin/apt-get", "update"],
            ["/usr/bin/apt-get", "install", "-y", "--no-install-recommends", "chromium"],
        )
    elif app_id == "bluetooth":
        commands = (
            ["/usr/bin/apt-get", "update"],
            ["/usr/bin/apt-get", "install", "-y", "--no-install-recommends", "bluez", "libspa-0.2-bluetooth", "blueman"],
            ["/usr/bin/systemctl", "enable", "--now", "bluetooth.service"],
        )
    elif app_id == "limusic":
        commands = []
        if not os.path.isfile("/usr/bin/snap"):
            commands.extend((
                ["/usr/bin/apt-get", "update"],
                ["/usr/bin/apt-get", "install", "-y", "--no-install-recommends", "snapd"],
            ))
        commands.extend((
            ["/usr/bin/systemctl", "enable", "--now", "snapd.socket"],
            ["/usr/bin/snap", "debug", "confinement"],
            ["/usr/bin/snap", "install", "limusic"],
        ))
    else:
        raise ValueError(f"Unsupported app ID: {app_id}")

    for command in commands:
        if command[:3] == ["/usr/bin/snap", "debug", "confinement"]:
            result = subprocess.run(command, capture_output=True, text=True, check=False, timeout=30)
            confinement = (result.stdout or "").strip().lower()
            print(f"Snap confinement: {confinement or 'unavailable'}", flush=True)
            if result.returncode != 0 or confinement != "strict":
                print("LiMusic Snap requires strict AppArmor confinement, which is unavailable on this system.", file=sys.stderr, flush=True)
                print("snapd may already have been installed and enabled. Reboot once, then retry; if confinement is still not strict, this DietPi image is not currently supported.", file=sys.stderr, flush=True)
                return False
            continue
        if not run(command):
            print(f"Installation failed while running: {command[0]}", file=sys.stderr, flush=True)
            if app_id == "limusic":
                print("If snapd was just installed, reboot and retry the LiMusic install.", file=sys.stderr, flush=True)
            return False
    if not is_installed(app_id):
        print(f"The package manager did not report {app_id} as installed.", file=sys.stderr, flush=True)
        return False
    print(f"Installed {app_id}.", flush=True)
    if app_id == "bluetooth":
        print("Restart the TV session once so WirePlumber loads the newly installed Bluetooth plugin.", flush=True)
    return True


def main(argv=None):
    argv = list(sys.argv[1:] if argv is None else argv)
    if argv == ["--status"]:
        print(json.dumps(installed_apps(), sort_keys=True))
        return 0
    if not argv or argv[0] != "--install" or len(argv) < 2:
        print("Usage: tv-app-store-admin --status | --install fladder [youtube] [limusic] [bluetooth]", file=sys.stderr)
        return 2
    if os.geteuid() != 0:
        print("App installation must run with administrator authorization.", file=sys.stderr)
        return 1
    requested = argv[1:]
    if len(set(requested)) != len(requested) or any(app_id not in APP_IDS for app_id in requested):
        print("Only catalog app IDs may be installed.", file=sys.stderr)
        return 2

    succeeded = True
    for app_id in requested:
        if is_installed(app_id):
            print(f"Already installed: {app_id}.", flush=True)
        elif not install_app(app_id):
            succeeded = False
    return 0 if succeeded else 1


if __name__ == "__main__":
    raise SystemExit(main())
PYEOF
chmod 755 /usr/local/sbin/tv-app-store-admin

cat > /usr/local/bin/tv-app-store << 'PYEOF'
#!/usr/bin/env python3
import json
import os
import pwd
import queue
import re
import signal
import shutil
import stat
import subprocess
import sys
import threading
import tkinter as tk
from pathlib import Path

sys.path.insert(0, "/usr/local/lib")
from tv_ui import AMBER, BG_CANVAS, BG_CARD, BG_ELEVATED, BG_FOCUS, BORDER_SUB, CORAL, IVORY, MINT, STONE, PillBadge, RoundedCard

ADMIN_PATH = "/usr/local/sbin/tv-app-store-admin"
ASKPASS_PATH = "/usr/local/bin/tv-update-askpass"
SUDO_PATH = "/usr/bin/sudo"
APPS = (
    ("fladder", "Jellyfin · Fladder", "Native Jellyfin client installed from Flathub."),
    ("youtube", "YouTube · Chromium", "Chromium TV mode. Existing VacuumTube installs remain preferred by the YouTube launcher."),
    ("limusic", "LiMusic Desktop · Android link", "Unofficial community ARM64 Snap of LiMusic Desktop. Link the Android app to control this Pi's player; this is not generic phone-audio casting. Audio plays on the Pi. Requires snapd and strict AppArmor confinement. Listen Together syncs playback state, not audio."),
    ("bluetooth", "Bluetooth Audio · A2DP", "Receive phone audio over Bluetooth A2DP. Installs BlueZ, PipeWire Bluetooth, and Blueman. Restart the TV session after install; pair with discoverability enabled only briefly."),
)


def current_session_username():
    if os.geteuid() == 0:
        return None
    try:
        account = pwd.getpwuid(os.getuid())
    except KeyError:
        return None
    return account.pw_name if account.pw_uid > 0 and re.fullmatch(r"[A-Za-z0-9_.-]+", account.pw_name) and not account.pw_name.startswith("-") else None


def is_root_managed_file(path, executable=False):
    candidate = Path(path)
    try:
        if not candidate.is_absolute() or candidate.is_symlink():
            return False
        info = os.lstat(candidate)
        if not stat.S_ISREG(info.st_mode) or info.st_uid != 0 or info.st_mode & 0o022:
            return False
        if executable and not os.access(candidate, os.X_OK):
            return False
        directory = candidate.parent
        while True:
            info = os.lstat(directory)
            if not stat.S_ISDIR(info.st_mode) or info.st_uid != 0 or info.st_mode & 0o022:
                return False
            parent = directory.parent
            if parent == directory:
                break
            directory = parent
        return True
    except OSError:
        return False


def build_install_command(app_ids, sudo_path=SUDO_PATH, admin_path=ADMIN_PATH):
    allowed = {app_id for app_id, _title, _description in APPS}
    if not app_ids or len(set(app_ids)) != len(app_ids) or any(app_id not in allowed for app_id in app_ids):
        raise ValueError("Select one or more apps from the catalog.")
    return [sudo_path, "-A", "--", admin_path, "--install", *app_ids]


def read_installed_apps(admin_path=ADMIN_PATH):
    if not is_root_managed_file(admin_path, executable=True):
        raise RuntimeError(f"The app catalog helper is missing or not root-managed: {admin_path}")
    result = subprocess.run([admin_path, "--status"], capture_output=True, text=True, check=False, timeout=15)
    if result.returncode != 0:
        raise RuntimeError((result.stderr or result.stdout or "Could not check installed apps.").strip())
    data = json.loads(result.stdout)
    if not isinstance(data, dict):
        raise RuntimeError("The app status response was invalid.")
    return {app_id: bool(data.get(app_id)) for app_id, _title, _description in APPS}


def youtube_launcher_available(installed):
    return bool(
        installed.get("youtube")
        or shutil.which("vacuumtube")
        or os.access("/opt/VacuumTube/vacuumtube", os.X_OK)
    )


def replace_main_entries(config_path, installed):
    path = Path(config_path)
    if path.is_symlink() or not path.is_file() or path.stat().st_uid != os.getuid():
        raise RuntimeError("The Flex Launcher config is missing or is not owned by this TV account.")
    text = path.read_text(encoding="utf-8")
    lines = text.splitlines()
    try:
        start = next(i for i, line in enumerate(lines) if line.strip() == "[Main]")
        end = next(i for i in range(start + 1, len(lines)) if lines[i].strip().startswith("["))
    except StopIteration as error:
        raise RuntimeError("Could not locate the Flex Launcher Main menu section.") from error

    app_commands = {"/usr/local/bin/launch-fladder", "/usr/local/bin/launch-youtube", "/usr/local/bin/launch-limusic", "/usr/local/bin/launch-bluetooth-audio", ":submenu Options"}
    custom_entries = []
    other_lines = []
    for line in lines[start + 1:end]:
        match = re.match(r"\s*Entry\d+=(.*)", line)
        if not match:
            other_lines.append(line)
        elif match.group(1).rsplit(";", 1)[-1].strip() not in app_commands:
            custom_entries.append(match.group(1))

    entries = []
    next_index = 1
    icon_dir = path.parent / "assets/icons"
    if installed.get("fladder"):
        entries.append(f"Entry{next_index}=Jellyfin;{icon_dir / 'jellyfin.png'};/usr/local/bin/launch-fladder")
        next_index += 1
    if youtube_launcher_available(installed):
        entries.append(f"Entry{next_index}=YouTube;{icon_dir / 'youtube.png'};/usr/local/bin/launch-youtube")
        next_index += 1
    if installed.get("limusic"):
        entries.append(f"Entry{next_index}=LiMusic;{icon_dir / 'limusic.png'};/usr/local/bin/launch-limusic")
        next_index += 1
    if installed.get("bluetooth"):
        entries.append(f"Entry{next_index}=Bluetooth Audio;{icon_dir / 'bluetooth.png'};/usr/local/bin/launch-bluetooth-audio")
        next_index += 1
    for entry in custom_entries:
        entries.append(f"Entry{next_index}={entry}")
        next_index += 1
    entries.append(f"Entry{next_index}=Options;{icon_dir / 'options.png'};:submenu Options")
    lines[start + 1:end] = entries + other_lines

    temporary = path.with_name(path.name + ".app-store-tmp")
    if temporary.exists() or temporary.is_symlink():
        raise RuntimeError("A temporary Flex config file already exists; remove it before continuing.")
    temporary.write_text("\n".join(lines) + "\n", encoding="utf-8")
    temporary.chmod(stat.S_IMODE(path.stat().st_mode))
    os.replace(temporary, path)


def find_flex_launcher_ancestor():
    pid = os.getppid()
    while pid > 1:
        try:
            name = Path(f"/proc/{pid}/comm").read_text().strip()
            status = Path(f"/proc/{pid}/status").read_text()
            match = re.search(r"(?m)^PPid:\s+(\d+)$", status)
            if match is None:
                return None
            parent = int(match.group(1))
        except (OSError, ValueError, IndexError):
            return None
        if name == "flex-launcher":
            return pid
        pid = parent
    return None


class InstallTask:
    def __init__(self, app_ids, output_queue):
        self.app_ids = tuple(app_ids)
        self.output_queue = output_queue

    def run(self):
        if current_session_username() is None:
            return False, "Run the app store from the non-root TV session."
        try:
            command = build_install_command(self.app_ids)
        except ValueError as error:
            return False, str(error)
        for path, executable in ((ADMIN_PATH, True), (ASKPASS_PATH, True), (SUDO_PATH, True)):
            if not is_root_managed_file(path, executable):
                return False, f"Refusing privileged install: {path} is missing or not root-managed."
        environment = os.environ.copy()
        environment["SUDO_ASKPASS"] = ASKPASS_PATH
        try:
            process = subprocess.Popen(command, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, errors="replace", shell=False, start_new_session=True, bufsize=1, env=environment)
            recent = []
            if process.stdout:
                for line in process.stdout:
                    clean = re.sub(r"\x1b\[[0-9;]*m", "", line).rstrip()
                    if clean:
                        self.output_queue.put(clean)
                        recent = (recent + [clean])[-5:]
                process.stdout.close()
            code = process.wait()
        except OSError as error:
            return False, f"Could not start app installation: {error}"
        return (True, "Selected apps are installed.") if code == 0 else (False, f"App installation failed (exit code {code}).\n" + "\n".join(recent))


class AppStore(tk.Tk):
    def __init__(self):
        super().__init__()
        self.title("App Store")
        self.configure(bg=BG_CANVAS)
        self.attributes("-fullscreen", True)
        self.protocol("WM_DELETE_WINDOW", self.destroy)
        self.bind("<Escape>", lambda _event: self.destroy() if not self.applying else None)
        self.bind("<BackSpace>", lambda _event: self.destroy() if not self.applying else None)
        self.bind("<Up>", self.focus_previous)
        self.bind("<Down>", self.focus_next)
        self.session_user = current_session_username()
        self.installed = read_installed_apps()
        self.variables = {}
        self.controls = []
        self.focus_index = 0
        self.applying = False
        self.pending_install = None
        self.task_thread = None
        self.output_queue = queue.Queue()

        header = tk.Frame(self, bg=BG_CANVAS)
        header.pack(fill="x", padx=64, pady=(34, 10))
        title = tk.Frame(header, bg=BG_CANVAS)
        title.pack(side="left")
        tk.Label(title, text="APP CATALOG", font=("DejaVu Sans", 13, "bold"), fg=AMBER, bg=BG_CANVAS).pack(anchor="w")
        tk.Label(title, text="Choose what to install", font=("DejaVu Sans", 30, "bold"), fg=IVORY, bg=BG_CANVAS).pack(anchor="w")
        PillBadge(header, text="CURATED · ARM64", fg=MINT, bg=BG_CARD, border=BORDER_SUB).pack(side="right")

        workspace = tk.Frame(self, bg=BG_CANVAS)
        workspace.pack(fill="both", expand=True, padx=110, pady=12)
        card = RoundedCard(workspace, radius=24, bg_color=BG_CARD, border_color=BORDER_SUB, pad_x=36, pad_y=28)
        card.pack(fill="both", expand=True)
        content = card.inner
        tk.Label(content, text="Select apps, then choose Install selected. Administrator authorization is required; no passwordless install permission is added.", font=("DejaVu Sans", 15), fg=STONE, bg=BG_CARD, wraplength=1200, justify="left").pack(anchor="w", pady=(0, 18))

        for app_id, title_text, description in APPS:
            self.add_app_row(content, app_id, title_text, description)

        self.status = tk.Label(content, text="Installed apps are marked. Selected apps are installed only after confirmation.", font=("DejaVu Sans", 14), fg=STONE, bg=BG_ELEVATED, padx=18, pady=14, anchor="w", justify="left", wraplength=1200)
        self.status.pack(fill="x", pady=(18, 12))
        actions = tk.Frame(content, bg=BG_CARD)
        actions.pack(fill="x")
        self.restart_button = tk.Button(actions, text="Restart Flex Launcher", command=self.restart_launcher, state="disabled", font=("DejaVu Sans", 15), fg=IVORY, bg=BG_ELEVATED, activebackground=BG_FOCUS, relief="flat", padx=24, pady=12)
        self.restart_button.pack(side="left")
        self.bind_remote_activate(self.restart_button)
        self.cancel_button = tk.Button(actions, text="Cancel", command=self.cancel_confirmation, state="disabled", font=("DejaVu Sans", 15), fg=IVORY, bg=BG_ELEVATED, relief="flat", padx=24, pady=12)
        self.cancel_button.pack(side="right", padx=(0, 10))
        self.bind_remote_activate(self.cancel_button)
        self.install_button = tk.Button(actions, text="Install selected", command=self.confirm_install, font=("DejaVu Sans", 17, "bold"), fg=IVORY, bg="#30240F", activebackground="#493611", activeforeground=IVORY, relief="flat", padx=28, pady=14)
        self.install_button.pack(side="right")
        self.bind_remote_activate(self.install_button)
        tk.Label(self, text="↑ / ↓ Navigate   •   OK / Space Select   •   Back / Esc Close", font=("DejaVu Sans", 12, "bold"), fg=STONE, bg=BG_CANVAS).pack(fill="x", padx=64, pady=(4, 22))
        self.after(100, self.set_initial_focus)

    def add_app_row(self, parent, app_id, title, description):
        row = tk.Frame(parent, bg=BG_ELEVATED, padx=18, pady=12, highlightthickness=1, highlightbackground=BORDER_SUB)
        row.pack(fill="x", pady=5)
        installed = self.installed.get(app_id, False)
        variable = tk.BooleanVar(value=installed)
        self.variables[app_id] = variable
        check = tk.Checkbutton(row, text=title, variable=variable, state="disabled" if installed else "normal", font=("DejaVu Sans", 17, "bold"), fg=IVORY, disabledforeground=MINT, selectcolor=BG_FOCUS, activebackground=BG_ELEVATED, activeforeground=IVORY, bg=BG_ELEVATED, anchor="w", padx=10)
        check.pack(side="left", fill="x", expand=True)
        self.bind_remote_activate(check)
        tk.Label(row, text=("INSTALLED" if installed else "AVAILABLE"), font=("DejaVu Sans", 11, "bold"), fg=MINT if installed else AMBER, bg=BG_ELEVATED).pack(side="right", padx=12)
        tk.Label(parent, text=description, font=("DejaVu Sans", 12), fg=STONE, bg=BG_CARD, anchor="w").pack(fill="x", padx=22, pady=(0, 5))
        self.controls.append(check)

    def add_unavailable_row(self, parent, title, description):
        row = tk.Frame(parent, bg=BG_ELEVATED, padx=18, pady=12, highlightthickness=1, highlightbackground=BORDER_SUB)
        row.pack(fill="x", pady=(10, 3))
        tk.Label(row, text=title, font=("DejaVu Sans", 17, "bold"), fg=STONE, bg=BG_ELEVATED, anchor="w").pack(side="left", fill="x", expand=True)
        tk.Label(row, text="NOT AVAILABLE", font=("DejaVu Sans", 11, "bold"), fg=CORAL, bg=BG_ELEVATED).pack(side="right", padx=12)
        tk.Label(parent, text=description, font=("DejaVu Sans", 12), fg=STONE, bg=BG_CARD, anchor="w", wraplength=1200).pack(fill="x", padx=22, pady=(0, 5))

    def set_initial_focus(self):
        for control in self.controls:
            if str(control.cget("state")) == "normal":
                control.focus_set()
                return
        self.install_button.focus_set()

    def focusables(self):
        controls = [control for control in self.controls if str(control.cget("state")) == "normal"]
        controls.append(self.install_button)
        if str(self.cancel_button.cget("state")) == "normal":
            controls.append(self.cancel_button)
        if str(self.restart_button.cget("state")) == "normal":
            controls.append(self.restart_button)
        return controls

    def focus_next(self, _event=None):
        controls = self.focusables()
        self.focus_index = (self.focus_index + 1) % len(controls)
        controls[self.focus_index].focus_set()
        return "break"

    def focus_previous(self, _event=None):
        controls = self.focusables()
        self.focus_index = (self.focus_index - 1) % len(controls)
        controls[self.focus_index].focus_set()
        return "break"

    def bind_remote_activate(self, widget):
        widget.bind("<Return>", lambda _event, target=widget: self.invoke_remote(target))
        widget.bind("<KP_Enter>", lambda _event, target=widget: self.invoke_remote(target))

    @staticmethod
    def invoke_remote(widget):
        if str(widget.cget("state")) == "normal":
            widget.invoke()
        return "break"

    def confirm_install(self):
        if self.pending_install is not None:
            self.start_install(self.pending_install)
            return
        selected = [app_id for app_id, variable in self.variables.items() if variable.get() and not self.installed.get(app_id)]
        if not selected:
            self.status.configure(text="Select an available app to install. Installed apps are already selected and cannot be removed here.", fg=AMBER)
            return
        self.pending_install = selected
        names = ", ".join(title for app_id, title, _description in APPS if app_id in selected)
        self.status.configure(text=f"Confirm install: {names}. This needs administrator authorization and cannot be canceled after it starts.", fg=AMBER)
        self.install_button.configure(text="Confirm install")
        self.cancel_button.configure(state="normal")
        for control in self.controls:
            control.configure(state="disabled")
        self.cancel_button.focus_set()

    def cancel_confirmation(self):
        self.pending_install = None
        self.install_button.configure(text="Install selected")
        self.cancel_button.configure(state="disabled")
        for index, (app_id, _title, _description) in enumerate(APPS):
            self.controls[index].configure(state="disabled" if self.installed.get(app_id) else "normal")
        self.status.configure(text="Installation canceled. Select apps, then choose Install selected.", fg=STONE)
        self.install_button.focus_set()

    def start_install(self, selected):
        self.pending_install = None
        self.applying = True
        self.cancel_button.configure(state="disabled")
        self.install_button.configure(state="disabled", text="Installing…")
        for control in self.controls:
            control.configure(state="disabled")
        self.status.configure(text="Starting authenticated installation…", fg=AMBER)
        self.task_thread = threading.Thread(target=self.run_install, args=(selected,), daemon=True)
        self.task_thread.start()
        self.after(150, self.poll_install)

    def run_install(self, selected):
        task = InstallTask(selected, self.output_queue)
        success, message = task.run()
        self.output_queue.put(("result", success, message))

    def poll_install(self):
        result = None
        while True:
            try:
                item = self.output_queue.get_nowait()
            except queue.Empty:
                break
            if isinstance(item, tuple) and item[0] == "result":
                result = item[1:]
            else:
                self.status.configure(text=str(item)[-1000:])
        if result is None:
            if self.applying:
                self.after(150, self.poll_install)
            return
        success, message = result
        self.applying = False
        try:
            self.installed = read_installed_apps()
            replace_main_entries(Path.home() / ".config/flex-launcher/config.ini", self.installed)
            self.restart_button.configure(state="normal")
            message += "\nThe launcher menu was updated. Select Restart Flex Launcher to reload it."
        except (OSError, RuntimeError, ValueError, json.JSONDecodeError) as error:
            success = False
            message += f"\nPackages may be installed, but the launcher menu could not be refreshed: {error}"
        self.status.configure(text=message, fg=MINT if success else CORAL)
        self.install_button.configure(state="normal", text="Install selected")
        self.cancel_button.configure(state="disabled")
        for index, (app_id, _title, _description) in enumerate(APPS):
            installed = self.installed.get(app_id, False)
            self.controls[index].configure(state="disabled" if installed else "normal")
            if installed:
                self.variables[app_id].set(True)

    def restart_launcher(self):
        pid = find_flex_launcher_ancestor()
        if pid is None:
            self.status.configure(text="Restart Flex Launcher manually to reload its app tiles.", fg=AMBER)
            return
        try:
            os.kill(pid, signal.SIGTERM)
            self.destroy()
        except OSError as error:
            self.status.configure(text=f"Could not restart Flex Launcher: {error}", fg=CORAL)


if __name__ == "__main__":
    try:
        app = AppStore()
    except (OSError, RuntimeError, ValueError, json.JSONDecodeError) as error:
        print(f"App Store could not start: {error}", file=sys.stderr)
        raise SystemExit(1)
    app.mainloop()
PYEOF
chmod 755 /usr/local/bin/tv-app-store
