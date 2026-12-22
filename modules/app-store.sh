# --- App store screen and fixed privileged app installer ---
log "Installing curated app store..."
cat > /usr/local/sbin/tv-app-store-admin << 'PYEOF'
#!/usr/bin/python3 -I
import json
import os
import shutil
import subprocess
import sys
from pathlib import Path

FLADDER_ID = "nl.jknaapen.fladder"
APP_IDS = ("fladder", "youtube", "limusic", "bluetooth", "vlc")
APT_PACKAGES = {
    "youtube": ("chromium",),
    "limusic": (
        "git", "build-essential", "cmake", "pkg-config", "libwebkit2gtk-4.1-dev",
        "libgtk-3-dev", "libssl-dev", "libdbus-1-dev", "libmpv-dev",
        "libxkbcommon-dev", "libxkbcommon-x11-dev", "libwayland-dev",
        "libfontconfig-dev", "libfreetype-dev",
    ),
    "bluetooth": ("bluez", "bluez-alsa-utils", "libasound2-plugins", "python3-dbus", "python3-gi"),
    "vlc": ("vlc",),
}
BLUETOOTH_SERVICES = ("bluetooth.service", "bluealsa.service")
GLOBAL_PLAYER = "bluealsa-aplay.service"


def systemctl_status(action, service):
    return subprocess.run(
        ["/usr/bin/systemctl", action, service], capture_output=True,
        text=True, check=False, timeout=10,
    )


def bluetooth_installed():
    for package in APT_PACKAGES["bluetooth"]:
        status = subprocess.run(
            ["/usr/bin/dpkg-query", "-W", "-f=${db:Status-Status}", package],
            stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
            text=True, check=False, timeout=10,
        )
        if status.returncode != 0 or status.stdout.strip() != "installed":
            return False
    for service in BLUETOOTH_SERVICES:
        for action in ("is-enabled", "is-active"):
            if systemctl_status(action, service).returncode != 0:
                return False
    # The TV session runs its own player. The global player must stay off.
    enabled = systemctl_status("is-enabled", GLOBAL_PLAYER).stdout.strip()
    active = systemctl_status("is-active", GLOBAL_PLAYER).stdout.strip()
    return enabled in ("disabled", "masked", "masked-runtime") and active in ("inactive", "failed")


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
    if app_id == "limusic":
        directory = Path.home() / ".local/lib/tv-limusic"
        return all(
            (directory / name).is_file() and os.access(directory / name, os.X_OK)
            for name in ("limusic-native", "limusic-login")
        )
    if app_id == "bluetooth":
        return bluetooth_installed()
    if app_id == "vlc":
        return os.path.isfile("/usr/bin/vlc") and os.access("/usr/bin/vlc", os.X_OK)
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
    elif app_id in APT_PACKAGES:
        commands = (
            ["/usr/bin/apt-get", "update"],
            ["/usr/bin/apt-get", "install", "-y", "--no-install-recommends", *APT_PACKAGES[app_id]],
        )
        if app_id == "bluetooth":
            commands += (
                ["/usr/bin/systemctl", "disable", "--now", GLOBAL_PLAYER],
                ["/usr/bin/systemctl", "enable", "--now", *BLUETOOTH_SERVICES],
            )
    else:
        raise ValueError(f"Unsupported app ID: {app_id}")

    for command in commands:
        if not run(command):
            print(f"Installation failed while running: {command[0]}", file=sys.stderr, flush=True)
            return False
    if app_id == "limusic":
        print("LiMusic build dependencies are ready.", flush=True)
        return True
    if not is_installed(app_id):
        print(f"The system did not report {app_id} as installed.", file=sys.stderr, flush=True)
        return False
    print(f"Installed {app_id}.", flush=True)
    if app_id == "bluetooth":
        print("Restart the TV session to use Bluetooth audio.", flush=True)
    return True


def main(argv=None):
    argv = list(sys.argv[1:] if argv is None else argv)
    if argv == ["--status"]:
        print(json.dumps(installed_apps(), sort_keys=True))
        return 0
    if len(argv) < 2 or argv[0] != "--install":
        print(f"Usage: tv-app-store-admin --status | --install APP [APP ...]\nApps: {', '.join(APP_IDS)}", file=sys.stderr)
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
        # LiMusic's binaries belong to the TV account; sudo only installs its dependencies.
        if app_id != "limusic" and is_installed(app_id):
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
import shutil
import signal
import stat
import subprocess
import sys
import tempfile
import textwrap
import threading
import tkinter as tk
from collections import deque
from pathlib import Path

sys.path.insert(0, "/usr/local/lib")
from tv_surface import Deck

ADMIN_PATH = "/usr/local/sbin/tv-app-store-admin"
ASKPASS_PATH = "/usr/local/bin/tv-update-askpass"
SUDO_PATH = "/usr/bin/sudo"
LIMUSIC_BUILD_PATH = "/usr/local/bin/tv-build-limusic"
APPS = {
    "fladder": ("Jellyfin · Fladder", "Native Jellyfin client installed from Flathub."),
    "youtube": ("YouTube · Chromium", "Opens YouTube in TV mode. The launcher still prefers an existing VacuumTube install."),
    "limusic": ("LiMusic Desktop", "Link the Android app to control music playback on this TV. The native build can take a long time."),
    "bluetooth": ("Bluetooth Audio", "Play phone audio on the TV over Bluetooth. Restart the TV session after installing BlueZ and BlueALSA."),
    "vlc": ("VLC", "Play video and audio with VLC, installed from Debian."),
}
MAIN_TILES = (
    ("fladder", "Jellyfin", "jellyfin.png", "/usr/local/bin/launch-fladder"),
    ("youtube", "YouTube", "youtube.png", "/usr/local/bin/launch-youtube"),
    ("limusic", "LiMusic", "limusic.png", "/usr/local/bin/launch-limusic"),
    ("bluetooth", "Bluetooth Audio", "bluetooth.png", "/usr/local/bin/launch-bluetooth-audio"),
    ("vlc", "VLC", "vlc.png", "/usr/local/bin/launch-vlc"),
)
CATALOG_HINT = "↑ ↓  Browse     OK  Select     Back  Close"
OPERATION_ERRORS = (OSError, RuntimeError, ValueError, subprocess.SubprocessError)


def preview_text(text, limit):
    return textwrap.shorten(text, width=limit, placeholder="…")


def current_session_username():
    if os.geteuid() == 0:
        return None
    try:
        account = pwd.getpwuid(os.getuid())
    except KeyError:
        return None
    if account.pw_uid > 0 and re.fullmatch(r"[A-Za-z0-9_.-]+", account.pw_name) and not account.pw_name.startswith("-"):
        return account.pw_name
    return None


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
        for directory in candidate.parents:
            info = os.lstat(directory)
            if not stat.S_ISDIR(info.st_mode) or info.st_uid != 0 or info.st_mode & 0o022:
                return False
        return True
    except OSError:
        return False


def build_install_command(app_ids, sudo_path=SUDO_PATH, admin_path=ADMIN_PATH):
    if not app_ids or len(set(app_ids)) != len(app_ids) or any(app_id not in APPS for app_id in app_ids):
        raise ValueError("Select one or more apps from the catalog.")
    return [sudo_path, "-A", "--", admin_path, "--install", *app_ids]


def read_installed_apps(admin_path=ADMIN_PATH):
    if os.geteuid() == 0:
        raise RuntimeError("Run the app store from the non-root TV session.")
    if not is_root_managed_file(admin_path, executable=True):
        raise RuntimeError(f"The app catalog helper is missing or not root-managed: {admin_path}")
    result = subprocess.run([admin_path, "--status"], capture_output=True, text=True, check=False, timeout=15)
    if result.returncode != 0:
        raise RuntimeError((result.stderr or result.stdout or "Could not check installed apps.").strip())
    data = json.loads(result.stdout)
    if not isinstance(data, dict):
        raise RuntimeError("The app status response was invalid.")
    return {app_id: bool(data.get(app_id)) for app_id in APPS}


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

    app_commands = {command for _app, _label, _icon, command in MAIN_TILES} | {":submenu Options"}
    custom_entries = []
    other_lines = []
    for line in lines[start + 1:end]:
        match = re.match(r"\s*Entry\d+=(.*)", line)
        if not match:
            other_lines.append(line)
        elif match.group(1).rsplit(";", 1)[-1].strip() not in app_commands:
            custom_entries.append(match.group(1))

    icon_dir = path.parent / "assets/icons"
    available = dict(installed, youtube=youtube_launcher_available(installed))
    entries = [
        f"{label};{icon_dir / icon};{command}"
        for app, label, icon, command in MAIN_TILES if available.get(app)
    ]
    entries.extend(custom_entries)
    entries.append(f"Options;{icon_dir / 'options.png'};:submenu Options")
    lines[start + 1:end] = [f"Entry{i}={entry}" for i, entry in enumerate(entries, 1)] + other_lines

    updated = "\n".join(lines) + "\n"
    if updated == text:
        return
    handle = tempfile.NamedTemporaryFile(mode="w", encoding="utf-8", dir=path.parent, delete=False)
    temporary = Path(handle.name)
    try:
        with handle:
            handle.write(updated)
        temporary.chmod(stat.S_IMODE(path.stat().st_mode))
        os.replace(temporary, path)
    finally:
        temporary.unlink(missing_ok=True)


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
        except (OSError, ValueError):
            return None
        if name == "flex-launcher":
            return pid
        pid = parent
    return None


class InstallTask:
    def __init__(self, app_ids, progress):
        self.app_ids = tuple(app_ids)
        self.progress = progress

    def run(self):
        if current_session_username() is None:
            raise RuntimeError("Run the app store from the non-root TV session.")
        command = build_install_command(self.app_ids)
        paths = [ADMIN_PATH, ASKPASS_PATH, SUDO_PATH]
        if "limusic" in self.app_ids:
            paths.append(LIMUSIC_BUILD_PATH)
        for path in paths:
            if not is_root_managed_file(path, executable=True):
                raise RuntimeError(f"Required installer is missing or not root-managed: {path}")
        environment = dict(os.environ, SUDO_ASKPASS=ASKPASS_PATH)
        self.run_stage("System installation", command, environment)
        if "limusic" in self.app_ids:
            self.run_stage("Building LiMusic", [LIMUSIC_BUILD_PATH], os.environ.copy())

    def run_stage(self, stage, command, environment):
        self.progress(stage, "")
        recent = deque(maxlen=3)
        with subprocess.Popen(
            command, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
            text=True, errors="replace", start_new_session=True, env=environment,
        ) as process:
            for line in process.stdout:
                clean = " ".join(re.sub(r"\x1b\[[0-?]*[ -/]*[@-~]", "", line).split())
                if clean:
                    self.progress(stage, preview_text(clean, 125))
                    recent.append(clean[:100])
            code = process.wait()
        if code:
            raise RuntimeError(f"{stage} failed (exit {code}).\n" + "\n".join(recent))


class AppStore(tk.Tk):
    def __init__(self):
        super().__init__()
        self.title("App Store")
        self.attributes("-fullscreen", True)
        self.deck = Deck(self, "App Store")
        self.installed = {}
        self.selected = set()
        self.restart_ready = False
        self.catalog_index = 0
        self.events = queue.Queue()
        self.protocol("WM_DELETE_WINDOW", self.back)
        for key, delta in (("Up", -1), ("Down", 1), ("Left", -1), ("Right", 1)):
            self.bind(f"<{key}>", lambda event, step=delta: self.move(step))
        for key in ("Return", "KP_Enter", "space"):
            self.bind(f"<{key}>", self.activate)
        for key in ("Escape", "BackSpace"):
            self.bind(f"<{key}>", self.back)
        self.deck.focus_set()
        self.load_catalog()

    def show(self, rows, index, heading, detail, hint=CATALOG_HINT):
        self.rows, self.index = rows, index
        self.heading, self.detail, self.hint = heading, detail, hint
        self.paint()

    def paint(self):
        self.deck.show([row[:2] for row in self.rows], self.index, self.heading, self.detail, self.hint)

    def catalog(self):
        self.page = "catalog"
        rows = []
        for app_id, (title, _description) in APPS.items():
            installed = self.installed[app_id]
            label = "Installed" if installed else "Selected" if app_id in self.selected else "Available"
            action = None if installed else lambda app=app_id: self.toggle(app)
            rows.append((title, label, action))
        rows.append(("Review installation", f"{len(self.selected)} selected", self.confirm if self.selected else None))
        if self.restart_ready:
            rows.append(("Restart Flex Launcher", "", self.restart_launcher))
        rows.append(("Close catalog", "", self.destroy))
        index = min(self.catalog_index, len(rows) - 1)
        heading, detail = self.catalog_preview(index)
        self.show(rows, index, heading, detail)

    def catalog_preview(self, index):
        if index < len(APPS):
            title, detail = tuple(APPS.values())[index]
            return title, detail
        if index == len(APPS):
            return "Review installation", "Select the apps you want, then review your choices before installing."
        if self.restart_ready and index == len(APPS) + 1:
            return "Reload app tiles", "Restart Flex Launcher to show new tiles on the home screen."
        return "Close catalog", "Return to Flex Launcher."

    def toggle(self, app_id):
        self.selected.symmetric_difference_update((app_id,))
        self.catalog()

    def confirm(self):
        self.page = "confirm"
        names = ", ".join(title for app, (title, _) in APPS.items() if app in self.selected)
        detail = "Administrator authorization is required."
        if "limusic" in self.selected:
            detail += " The LiMusic native build can take a long time."
        self.show(
            [("Cancel", "", self.catalog), ("Install apps", f"{len(self.selected)} selected", self.install)],
            0, "Confirm installation", f"{names}\n\n{detail}",
            "↑ ↓  Choose     OK  Confirm     Back  Cancel",
        )

    def move(self, delta):
        if self.page != "busy":
            self.index = (self.index + delta) % len(self.rows)
            if self.page == "catalog":
                self.catalog_index = self.index
                self.heading, self.detail = self.catalog_preview(self.index)
            self.paint()
        return "break"

    def activate(self, _event=None):
        action = self.rows[self.index][2]
        if action is not None:
            action()
        return "break"

    def back(self, _event=None):
        if self.page == "confirm" or (self.page == "result" and self.installed):
            self.catalog()
        elif self.page != "busy":
            self.destroy()
        return "break"

    def busy(self, activity, detail, work):
        self.page = "busy"
        self.show([(activity, "In progress", None)], 0, activity, detail, "Please wait")
        threading.Thread(target=work, daemon=True).start()
        self.after(125, self.poll)

    def load_catalog(self):
        def work():
            try:
                self.events.put(("catalog", read_installed_apps()))
            except OPERATION_ERRORS as error:
                self.events.put(("catalog_error", str(error)))
        self.busy("Checking apps", "Reading what is installed on this TV.", work)

    def install(self):
        requested = tuple(app_id for app_id in APPS if app_id in self.selected)
        self.busy("Installing apps", "Waiting for administrator authorization.", lambda: self.install_worker(requested))

    def install_worker(self, requested):
        installed, refreshed, errors = None, False, []
        try:
            task = InstallTask(requested, lambda stage, line: self.events.put(("progress", (stage, line))))
            task.run()
        except OPERATION_ERRORS as error:
            errors.append(str(error))
        try:
            installed = read_installed_apps()
            if not errors and any(not installed[app] for app in requested):
                errors.append("An installer finished without making every selected app available.")
            if any(installed[app] for app in requested):
                replace_main_entries(Path.home() / ".config/flex-launcher/config.ini", installed)
                refreshed = True
        except OPERATION_ERRORS as error:
            errors.append(f"Could not refresh app tiles: {error}")
        self.events.put(("installed", (requested, installed, refreshed, errors)))

    def poll(self):
        progress = None
        while True:
            try:
                event, data = self.events.get_nowait()
            except queue.Empty:
                break
            if event == "progress":
                progress = data
            elif event == "catalog":
                self.installed = data
                self.catalog()
                return
            elif event == "catalog_error":
                self.page = "result"
                self.show(
                    [("Try again", "", self.load_catalog), ("Close catalog", "", self.destroy)],
                    0, "Catalog unavailable", preview_text(data, 155), "↑ ↓  Choose     OK  Select     Back  Close",
                )
                return
            elif event == "installed":
                self.install_result(*data)
                return
        if progress is not None:
            stage, line = progress
            detail = "The native build can take a long time." if stage == "Building LiMusic" else "Administrator authorization may be required."
            self.show([(stage, "In progress", None)], 0, stage, f"{detail}\n\n{line}", "Please wait")
        self.after(125, self.poll)

    def install_result(self, requested, installed, refreshed, errors):
        self.page = "result"
        self.restart_ready |= refreshed
        if installed is not None:
            self.installed = installed
            self.selected.difference_update(app for app, present in installed.items() if present)
        bluetooth = "bluetooth" in requested and self.installed.get("bluetooth")
        hint = "↑ ↓  Choose     OK  Select     Back  Catalog"
        detail = preview_text(" ".join(errors), 155) if errors else "The selected apps are installed."
        if bluetooth:
            detail = "Restart the TV session to use Bluetooth audio.\n" + detail
        rows = [("Back to catalog", "", self.catalog)]
        if self.restart_ready:
            rows.append(("Restart Flex Launcher", "Reload tiles", self.restart_launcher))
        heading = "Installation needs attention" if errors else "Installation complete"
        self.show(rows, 0, heading, detail, hint)

    def restart_launcher(self):
        pid = find_flex_launcher_ancestor()
        try:
            if pid is None:
                raise RuntimeError("Close the catalog and restart Flex Launcher to reload its app tiles.")
            os.kill(pid, signal.SIGTERM)
        except (OSError, RuntimeError) as error:
            self.page = "result"
            self.show(
                [("Back to catalog", "", self.catalog), ("Close catalog", "", self.destroy)],
                0, "Could not restart Flex", str(error), "↑ ↓  Choose     OK  Select     Back  Catalog",
            )
        else:
            self.destroy()


if __name__ == "__main__":
    AppStore().mainloop()
PYEOF
chmod 755 /usr/local/bin/tv-app-store
