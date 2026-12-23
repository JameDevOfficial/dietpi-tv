# --- App store screen and fixed privileged app management ---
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
APP_IDS = ("fladder", "youtube", "limusic", "bluetooth", "vlc", "photos")
APT_PACKAGES = {
    "youtube": ("chromium",),
    "limusic": (
        "git", "build-essential", "cmake", "pkg-config", "lld", "libwebkit2gtk-4.1-dev",
        "libgtk-3-dev", "libssl-dev", "libdbus-1-dev", "libmpv-dev",
        "libxkbcommon-dev", "libxkbcommon-x11-dev", "libwayland-dev",
        "libfontconfig-dev", "libfreetype-dev",
    ),
    "bluetooth": ("bluez", "bluez-alsa-utils", "libasound2-plugins", "python3-dbus", "python3-gi"),
    "vlc": ("vlc",),
    "photos": ("feh",),
}
REMOVABLE_PACKAGES = {"vlc": "vlc", "photos": "feh"}
BLUETOOTH_SERVICES = ("bluetooth.service", "bluealsa.service")
GLOBAL_PLAYER = "bluealsa-aplay.service"


def systemctl_status(action, service):
    return subprocess.run(
        ["/usr/bin/systemctl", action, service], capture_output=True,
        text=True, check=False, timeout=10,
    )


def package_status(package):
    status = subprocess.run(
        ["/usr/bin/dpkg-query", "-W", "-f=${db:Status-Status}", package],
        stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
        text=True, check=False, timeout=10,
    )
    return status.stdout.strip() if status.returncode == 0 else ""


def package_present(package):
    return package_status(package) in (
        "half-installed", "unpacked", "half-configured", "triggers-awaited", "triggers-pending", "installed",
    )


def bluetooth_installed():
    if not all(package_status(package) == "installed" for package in APT_PACKAGES["bluetooth"]):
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
    if app_id in ("vlc", "photos"):
        executable = "/usr/bin/vlc" if app_id == "vlc" else "/usr/bin/feh"
        return os.path.isfile(executable) and os.access(executable, os.X_OK)
    return False


def installed_apps():
    status = {app_id: is_installed(app_id) for app_id in APP_IDS}
    status["removable"] = [
        app_id for app_id, package in REMOVABLE_PACKAGES.items() if package_present(package)
    ]
    return status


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


def uninstall_app(app_id):
    package = REMOVABLE_PACKAGES[app_id]
    if not package_present(package):
        return True
    # dpkg removes only the named package and refuses if packages depend on it.
    return run(["/usr/bin/dpkg", "--no-force-all", "--remove", package])


def main(argv=None):
    argv = list(sys.argv[1:] if argv is None else argv)
    if argv == ["--status"]:
        print(json.dumps(installed_apps(), sort_keys=True))
        return 0
    if len(argv) < 2 or argv[0] not in ("--install", "--uninstall"):
        print("Usage: tv-app-store-admin --status | --install APP [APP ...] | --uninstall APP", file=sys.stderr)
        return 2
    if os.geteuid() != 0:
        print("App management must run with administrator authorization.", file=sys.stderr)
        return 1
    requested = argv[1:]
    if argv[0] == "--uninstall":
        if len(requested) != 1 or requested[0] not in REMOVABLE_PACKAGES:
            print("Only individually supported catalog apps may be uninstalled.", file=sys.stderr)
            return 2
        return 0 if uninstall_app(requested[0]) else 1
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
import fcntl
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
    "photos": ("Photos", "View local photos in a fullscreen slideshow."),
}
MAIN_TILES = (
    ("fladder", "Jellyfin", "jellyfin.png", "/usr/local/bin/launch-fladder"),
    ("youtube", "YouTube", "youtube.png", "/usr/local/bin/launch-youtube"),
    ("limusic", "LiMusic", "limusic.png", "/usr/local/bin/launch-limusic"),
    ("bluetooth", "Bluetooth Audio", "bluetooth.png", "/usr/local/bin/launch-bluetooth-audio"),
    ("vlc", "VLC", "vlc.png", "/usr/local/bin/launch-vlc"),
    ("photos", "Photos", "photos.png", "/usr/local/bin/launch-photos"),
)
APP_COMMANDS = {app: command for app, _label, _icon, command in MAIN_TILES}
UNINSTALL_SCOPE = {
    "limusic": "Remove only the two LiMusic programs from this TV account. Settings and build dependencies stay.",
    "vlc": "Remove the Debian VLC app for all users. Media, settings and dependencies stay.",
    "photos": "Remove the Debian feh app for all users. Photos, settings and dependencies stay.",
}
SYSTEM_UNINSTALL = UNINSTALL_SCOPE.keys() - {"limusic"}
ENTRY_PATTERN = re.compile(r"\s*Entry\d+=(.*)")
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


def build_uninstall_command(app_id):
    if app_id not in SYSTEM_UNINSTALL:
        raise ValueError("Select an app that supports system removal.")
    return [SUDO_PATH, "-A", "--", ADMIN_PATH, "--uninstall", app_id]


def read_installed_apps(admin_path=ADMIN_PATH):
    if os.geteuid() == 0:
        raise RuntimeError("Run the app store from the non-root TV session.")
    if not is_root_managed_file(admin_path, executable=True):
        raise RuntimeError(f"The app catalog helper is missing or not root-managed: {admin_path}")
    result = subprocess.run([admin_path, "--status"], capture_output=True, text=True, check=False, timeout=15)
    if result.returncode != 0:
        raise RuntimeError((result.stderr or result.stdout or "Could not check installed apps.").strip())
    data = json.loads(result.stdout)
    if not isinstance(data, dict) or any(type(data.get(app_id)) is not bool for app_id in APPS):
        raise RuntimeError("The app status response was invalid.")
    removable = data.get("removable")
    if not isinstance(removable, list):
        raise RuntimeError("The app removal status was invalid.")
    return {app_id: data[app_id] for app_id in APPS} | {"removable": removable}


def youtube_launcher_available(installed):
    return bool(
        installed.get("youtube")
        or shutil.which("vacuumtube")
        or os.access("/opt/VacuumTube/vacuumtube", os.X_OK)
    )


def read_account_file(path, default=None):
    try:
        info = path.lstat()
    except FileNotFoundError:
        if default is not None:
            return default
        raise
    if not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid():
        raise RuntimeError(f"{path.name} must be a regular file owned by this TV account.")
    return path.read_text(encoding="utf-8")


def atomic_write(path, text, mode=0o600):
    handle = tempfile.NamedTemporaryFile(mode="w", encoding="utf-8", dir=path.parent, delete=False)
    temporary = Path(handle.name)
    try:
        with handle:
            handle.write(text)
        temporary.chmod(mode)
        os.replace(temporary, path)
    finally:
        temporary.unlink(missing_ok=True)


def entry_parts(line):
    match = ENTRY_PATTERN.fullmatch(line)
    if match is None:
        return []
    return match.group(1).split(";", 2)


def entry_command(line):
    parts = entry_parts(line)
    return parts[2].strip() if len(parts) == 3 else ""


def launcher_path(command):
    return bool(re.fullmatch(r"/[^\s;]+", command))


def replace_main_entries(config_path, installed, visibility=None):
    path = Path(config_path)
    directory = os.open(path.parent, os.O_RDONLY | os.O_DIRECTORY)
    try:
        fcntl.flock(directory, fcntl.LOCK_EX)
        return reconcile_main_entries(path, installed, visibility)
    finally:
        os.close(directory)


def reconcile_main_entries(path, installed, visibility):
    text = read_account_file(path)
    lines = text.splitlines()
    try:
        start = next(i for i, line in enumerate(lines) if line.strip() == "[Main]")
    except StopIteration as error:
        raise RuntimeError("Could not locate the Flex Launcher Main menu section.") from error
    end = next((i for i in range(start + 1, len(lines)) if lines[i].strip().startswith("[")), len(lines))

    available_path = path.with_name("available-apps.json")
    hidden_path = path.parent.parent / "dietpi-tv/hidden-apps.json"
    previous = json.loads(read_account_file(available_path, "[]"))
    hidden_values = json.loads(read_account_file(hidden_path, "[]"))
    if not isinstance(previous, list) or not all(
        isinstance(line, str) and "\n" not in line and "\r" not in line and len(entry_parts(line)) == 3
        for line in previous
    ):
        raise ValueError("available-apps.json must be a list of complete Flex app entries.")
    if not isinstance(hidden_values, list) or not all(
        isinstance(command, str) and launcher_path(command) for command in hidden_values
    ):
        raise ValueError("hidden-apps.json must be a list of absolute launcher paths.")
    hidden = set(hidden_values)

    # Keep custom tiles from the active config and retain absent ones from the inventory.
    # Preserve the generated metadata of known apps; installation status is authoritative.
    home = [line for line in lines[start + 1:end] if ENTRY_PATTERN.fullmatch(line)]
    known_commands = set(APP_COMMANDS.values())
    generated = {entry_command(line): line for line in previous if entry_command(line) in known_commands}
    preserved_commands = known_commands | {":submenu Options"}
    home_commands = {entry_command(line) for line in home}
    entries = []
    icon_dir = path.parent / "assets/icons"
    available = dict(installed, youtube=youtube_launcher_available(installed))
    for app, label, icon, command in MAIN_TILES:
        if available.get(app):
            entries.append(generated.get(command, f"Entry0={label};{icon_dir / icon};{command}"))
    entries.extend(line for line in home if entry_command(line) not in preserved_commands)
    entries.extend(line for line in previous
                   if entry_command(line) not in home_commands | preserved_commands)

    if visibility is not None:
        command, make_hidden = visibility
        if not launcher_path(command) or command not in {entry_command(line) for line in entries}:
            raise ValueError("This app no longer has a Home tile.")
        if make_hidden:
            hidden.add(command)
        else:
            hidden.discard(command)

    manifest = [f"Entry{i}={ENTRY_PATTERN.fullmatch(line).group(1)}"
                for i, line in enumerate(entries, 1) if len(entry_parts(line)) == 3]
    visible = [ENTRY_PATTERN.fullmatch(line).group(1)
               for line in entries if entry_command(line) not in hidden]
    options = next((ENTRY_PATTERN.fullmatch(line).group(1) for line in home
                    if entry_command(line) == ":submenu Options"),
                   f"Options;{icon_dir / 'options.png'};:submenu Options")
    visible.append(options)
    other_lines = [line for line in lines[start + 1:end] if not ENTRY_PATTERN.fullmatch(line)]
    lines[start + 1:end] = [f"Entry{i}={entry}" for i, entry in enumerate(visible, 1)] + other_lines
    updated = "\n".join(lines) + "\n"

    if read_account_file(path) != text:
        raise RuntimeError("Flex Launcher config changed while refreshing Home. Try again.")
    if manifest != previous or not available_path.exists():
        atomic_write(available_path, json.dumps(manifest, indent=2) + "\n")
    if hidden != set(hidden_values):
        hidden_path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
        atomic_write(hidden_path, json.dumps(sorted(hidden), indent=2) + "\n")
    if updated != text:
        atomic_write(path, updated, stat.S_IMODE(path.stat().st_mode))
    return manifest, hidden, updated != text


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
        run_stage("System installation", command, environment, self.progress)
        if "limusic" in self.app_ids:
            run_stage("Building LiMusic", [LIMUSIC_BUILD_PATH], os.environ.copy(), self.progress)


def run_stage(stage, command, environment, progress):
    progress(stage, "")
    recent = deque(maxlen=3)
    build_failure, build_log = "", ""
    with subprocess.Popen(
        command, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
        text=True, errors="replace", start_new_session=True, env=environment,
    ) as process:
        for line in process.stdout:
            clean = " ".join(re.sub(r"\x1b\[[0-?]*[ -/]*[@-~]", "", line).split())
            if clean:
                progress(stage, preview_text(clean, 125))
                if stage == "Building LiMusic" and clean.startswith("LiMusic failed while "):
                    build_failure = f"{clean}\n{recent[-1]}" if recent else clean
                elif stage == "Building LiMusic" and clean.startswith("Full build log: "):
                    build_log = clean.replace(f"{Path.home()}/", "~/", 1)
                recent.append(clean[:100])
        code = process.wait()
    if code:
        if build_failure and build_log:
            raise RuntimeError(f"{build_failure}\n{build_log}")
        raise RuntimeError(f"{stage} failed (exit {code}).\n" + "\n".join(recent))


def uninstall_limusic():
    home = Path.home().resolve()
    binaries = home / ".local/lib/tv-limusic"
    if binaries.resolve() != binaries:
        raise RuntimeError("The LiMusic program directory must not be a symlink.")
    cache = home / ".cache/tv-limusic"
    cache.mkdir(parents=True, exist_ok=True)
    with (cache / "build.lock").open("a") as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError as error:
            raise RuntimeError("Wait for LiMusic to finish building, then try again.") from error
        programs = [binaries / name for name in ("limusic-native", "limusic-login")]
        for program in programs:
            if program.exists() and not program.is_file():
                raise RuntimeError(f"{program.name} is not a LiMusic program file.")
        for program in programs:
            program.unlink(missing_ok=True)


class AppStore(tk.Tk):
    def __init__(self):
        super().__init__()
        self.title("App Store")
        self.attributes("-fullscreen", True)
        self.deck = Deck(self, "App Store")
        self.installed = {}
        self.home_entries = []
        self.hidden = set()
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
        self.catalog_details = []
        rows = []
        home_commands = {entry_command(line) for line in self.home_entries}
        for app_id, (title, description) in APPS.items():
            command = APP_COMMANDS[app_id]
            installed = self.installed[app_id] or command in home_commands or app_id in self.installed.get("removable", [])
            label = "Installed" if installed else "Selected" if app_id in self.selected else "Available"
            if installed:
                if command in self.hidden:
                    label = "Hidden from Home"
                action = lambda app=app_id, name=title, path=command: self.manage(app, name, path)
                description += "\n\nSelect to manage this app."
            else:
                action = lambda app=app_id: self.toggle(app)
            rows.append((title, label, action))
            self.catalog_details.append((title, description))
        custom = {}
        for line in self.home_entries:
            command = entry_command(line)
            if launcher_path(command) and command not in APP_COMMANDS.values():
                custom.setdefault(command, entry_parts(line)[0])
        for command, title in custom.items():
            label = "Hidden from Home" if command in self.hidden else "On Home"
            rows.append((title, label, lambda name=title, path=command: self.manage(None, name, path)))
            self.catalog_details.append((title, "Manage this custom Home tile."))
        rows.append(("Review installation", f"{len(self.selected)} selected", self.confirm if self.selected else None))
        self.catalog_details.append(("Review installation", "Select the apps you want, then review your choices before installing."))
        rows.append(("Reload Home", "", self.restart_launcher))
        self.catalog_details.append(("Reload Home", "Restart Flex Launcher to show changes on Home."))
        rows.append(("Close catalog", "", self.destroy))
        self.catalog_details.append(("Close catalog", "Return to Flex Launcher."))
        index = min(self.catalog_index, len(rows) - 1)
        heading, detail = self.catalog_preview(index)
        self.show(rows, index, heading, detail)

    def catalog_preview(self, index):
        return self.catalog_details[index]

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

    def manage(self, app_id, title, command):
        self.page = "manage"
        hidden = command in self.hidden
        visibility = "Restore to Home" if hidden else "Hide from Home"
        rows = []
        detail = ""
        if command in {entry_command(line) for line in self.home_entries}:
            rows.append((visibility, "", lambda: self.change_visibility(command, not hidden)))
            detail = "This changes the Home tile only. The app and its settings stay installed."
        if app_id == "limusic" or (app_id in SYSTEM_UNINSTALL and app_id in self.installed["removable"]):
            rows.append(("Uninstall app", "", lambda: self.confirm_uninstall(app_id, title, command)))
        elif app_id == "bluetooth":
            detail += "\n\nBluetooth uses shared system services and cannot be uninstalled here."
        if app_id == "youtube" and not self.installed["youtube"]:
            choice = "Deselect Chromium fallback" if app_id in self.selected else "Select Chromium fallback"
            rows.append((choice, "", self.toggle_youtube_fallback))
        rows.append(("Back to catalog", "", self.catalog))
        self.show(rows, 0, title, detail.strip(), "↑ ↓  Choose     OK  Select     Back  Catalog")

    def toggle_youtube_fallback(self):
        self.selected.symmetric_difference_update(("youtube",))
        self.manage("youtube", APPS["youtube"][0], APP_COMMANDS["youtube"])

    def confirm_uninstall(self, app_id, title, command):
        self.page = "confirm_uninstall"
        self.cancel_uninstall = lambda: self.manage(app_id, title, command)
        detail = UNINSTALL_SCOPE[app_id]
        if app_id in SYSTEM_UNINSTALL:
            detail += "\n\nAdministrator authorization is required."
        self.show(
            [("Cancel", "", self.cancel_uninstall), ("Uninstall", title, lambda: self.uninstall(app_id))],
            0, f"Uninstall {title}?", detail,
            "↑ ↓  Choose     OK  Select     Back  Cancel",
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
        if self.page == "confirm_uninstall":
            self.cancel_uninstall()
        elif self.page in ("confirm", "manage") or (self.page == "result" and self.installed):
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
                installed = read_installed_apps()
                home = replace_main_entries(Path.home() / ".config/flex-launcher/config.ini", installed)
                self.events.put(("catalog", (installed, home)))
            except OPERATION_ERRORS as error:
                self.events.put(("catalog_error", str(error)))
        self.busy("Checking apps", "Reading what is installed on this TV.", work)

    def install(self):
        requested = tuple(app_id for app_id in APPS if app_id in self.selected)
        self.busy("Installing apps", "Waiting for administrator authorization.", lambda: self.install_worker(requested))

    def install_worker(self, requested):
        installed, home, errors = None, None, []
        try:
            task = InstallTask(requested, lambda stage, line: self.events.put(("progress", (stage, line))))
            task.run()
        except OPERATION_ERRORS as error:
            errors.append(str(error))
        try:
            installed = read_installed_apps()
            if not errors and any(not installed[app] for app in requested):
                errors.append("An installer finished without making every selected app available.")
            home = replace_main_entries(Path.home() / ".config/flex-launcher/config.ini", installed)
        except OPERATION_ERRORS as error:
            errors.append(f"Could not refresh app tiles: {error}")
        self.events.put(("installed", (requested, installed, home, errors)))

    def change_visibility(self, command, make_hidden):
        heading = "App hidden" if make_hidden else "App restored"
        message = "The app remains installed." if make_hidden else "The app is back on Home."
        self.busy("Updating Home", "Saving your tile preference.", lambda: self.management_worker(
            heading, message, visibility=(command, make_hidden),
        ))

    def uninstall(self, app_id):
        removed = APPS[app_id][0]
        self.busy("Uninstalling app", "Removing the selected app.", lambda: self.management_worker(
            "Uninstall complete", f"{removed} was removed. User data was kept.", remove=app_id,
        ))

    def management_worker(self, heading, message, visibility=None, remove=None):
        installed, home, errors = None, None, []
        if remove is not None:
            try:
                if current_session_username() is None:
                    raise RuntimeError("Run the app store from the non-root TV session.")
                if remove == "limusic":
                    uninstall_limusic()
                else:
                    command = build_uninstall_command(remove)
                    for path in (ADMIN_PATH, ASKPASS_PATH, SUDO_PATH):
                        if not is_root_managed_file(path, executable=True):
                            raise RuntimeError(f"Required uninstaller is missing or not root-managed: {path}")
                    run_stage(
                        "System removal", command, dict(os.environ, SUDO_ASKPASS=ASKPASS_PATH),
                        lambda stage, line: self.events.put(("progress", (stage, line))),
                    )
            except OPERATION_ERRORS as error:
                errors.append(str(error))
        try:
            installed = read_installed_apps()
            if remove is not None and not errors and (
                remove in installed["removable"] or installed[remove]
            ):
                errors.append("The app still appears to be installed.")
            home = replace_main_entries(Path.home() / ".config/flex-launcher/config.ini", installed, visibility)
        except OPERATION_ERRORS as error:
            errors.append(f"Could not refresh Home: {error}")
        self.events.put(("managed", (heading, message, installed, home, errors)))

    def update_status(self, installed, home):
        if installed is not None:
            self.installed = installed
            self.selected.difference_update(app for app in APPS if installed[app])
        if home is not None:
            self.home_entries, self.hidden, changed = home
            self.restart_ready |= changed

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
                self.update_status(*data)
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
            elif event == "managed":
                self.operation_result(*data)
                return
        if progress is not None:
            stage, line = progress
            detail = "The native build can take a long time." if stage == "Building LiMusic" else "Administrator authorization may be required."
            self.show([(stage, "In progress", None)], 0, stage, f"{detail}\n\n{line}", "Please wait")
        self.after(125, self.poll)

    def install_result(self, requested, installed, home, errors):
        bluetooth = "bluetooth" in requested and (installed or self.installed).get("bluetooth")
        detail = "The selected apps are installed."
        if errors:
            detail = "\n".join(preview_text(line, 125) for line in "\n".join(errors).splitlines()[:4])
        if bluetooth:
            detail = "Restart the TV session to use Bluetooth audio.\n" + detail
        heading = "Installation needs attention" if errors else "Installation complete"
        self.operation_result(heading, detail, installed, home)

    def operation_result(self, heading, detail, installed, home, errors=()):
        self.page = "result"
        self.update_status(installed, home)
        hint = "↑ ↓  Choose     OK  Select     Back  Catalog"
        rows = [("Back to catalog", "", self.catalog)]
        if self.restart_ready:
            rows.append(("Reload Home", "Restart Flex Launcher", self.restart_launcher))
        if errors:
            heading, detail = "App management needs attention", preview_text(" ".join(errors), 175)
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
