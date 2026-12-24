bluealsa_override=/etc/systemd/system/bluealsa.service.d/90-tv-receiver.conf
bluealsa_receiver_unit=$(cat << 'EOF'
[Service]
ExecStart=
ExecStart=/usr/bin/bluealsa -S -p a2dp-sink
EOF
)
if ! cmp -s "$bluealsa_override" <(printf '%s\n' "$bluealsa_receiver_unit"); then
    mkdir -p "$(dirname "$bluealsa_override")"
    printf '%s\n' "$bluealsa_receiver_unit" > "$bluealsa_override"
    systemctl daemon-reload
    if systemctl is-enabled --quiet bluealsa.service; then
        systemctl try-restart bluealsa.service
    fi
fi

airplay_missing=()
for package in libasound2-plugins python3-gi; do
    if ! dpkg-query -W -f='${db:Status-Status}' "$package" 2>/dev/null | grep -Fxq installed; then
        airplay_missing+=("$package")
    fi
done
new_shairport=false
if [[ ! -x /usr/local/bin/shairport-sync && ! -x /usr/bin/shairport-sync ]] &&
   ! dpkg-query -W -f='${db:Status-Status}' shairport-sync-airplay2 2>/dev/null | grep -Fxq installed &&
   ! systemctl cat shairport-sync.service >/dev/null 2>&1; then
    airplay_missing+=(shairport-sync)
    shairport_status=$(dpkg-query -W -f='${db:Status-Status}' shairport-sync 2>/dev/null || true)
    if [[ -z "$shairport_status" || "$shairport_status" == not-installed ]]; then
        # DietPi's package explicitly unmasks, enables, and starts its system
        # service. The drop-in keeps that first install and later upgrades idle.
        install -d /etc/systemd/system/shairport-sync.service.d
        cat > /etc/systemd/system/shairport-sync.service.d/90-tv-session-only.conf << 'EOF'
[Unit]
ConditionPathExists=!/dev/null
EOF
        systemctl mask shairport-sync.service
        new_shairport=true
    fi
fi
if (( ${#airplay_missing[@]} )); then
    log "Installing the AirPlay receiver package..."
    apt-get update 2>&1 | tee -a "$LOG_FILE"
    DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends "${airplay_missing[@]}" 2>&1 | tee -a "$LOG_FILE"
fi
if "$new_shairport"; then
    systemctl disable shairport-sync.service
    systemctl mask shairport-sync.service
fi

cat > /etc/tv-airplay.conf << 'EOF'
general = {
    name = "TV AirPlay";
    output_backend = "alsa";
    mdns_backend = "avahi";
    dbus_service_bus = "session";
    mpris_service_bus = "session";
};
alsa = {
    output_device = "pulse";
};
EOF

cat > /usr/local/bin/tv-airplay-session << 'PYEOF'
#!/usr/bin/python3
import fcntl
import os
from pathlib import Path
import shutil
import signal
import socket
import subprocess


class AirPlay:
    def __init__(self, runtime):
        self.environment = {
            **os.environ,
            "PULSE_SERVER": f"unix:{runtime}/pulse/native",
            "PULSE_PROP_OVERRIDE": "application.name='TV AirPlay'",
        }
        self.process = None
        self.state = "Off"

    def status(self):
        if self.process is not None and self.process.poll() is not None:
            self.process = None
            self.state = "Failed"
        return self.state

    def start(self):
        if self.status() == "On":
            return self.state
        executable = shutil.which("shairport-sync", path="/usr/local/bin:/usr/bin")
        if not executable:
            self.state = "Unavailable"
            return self.state
        try:
            service = subprocess.run(
                ["/usr/bin/systemctl", "is-active", "shairport-sync.service"],
                capture_output=True, text=True, timeout=2, check=False,
            )
            if service.stdout.strip() in ("active", "activating", "reloading"):
                self.state = "Conflict"
                return self.state
            subprocess.run(
                ["/usr/bin/pactl", "get-default-sink"], env=self.environment,
                stdout=subprocess.DEVNULL, check=True, timeout=2,
            )
            self.process = subprocess.Popen(
                [executable, "-c", "/etc/tv-airplay.conf"], env=self.environment,
            )
            self.state = "On"
        except (OSError, subprocess.SubprocessError) as exc:
            print(f"Could not start AirPlay: {exc}", flush=True)
            self.state = "Failed"
        return self.state

    def stop(self):
        if self.process is not None:
            if self.process.poll() is None:
                try:
                    self.process.terminate()
                    self.process.wait(timeout=3)
                except subprocess.TimeoutExpired:
                    self.process.kill()
                    self.process.wait()
            self.process = None
        self.state = "Off"
        return self.state


def main():
    runtime = Path(os.environ["XDG_RUNTIME_DIR"])
    owner = os.getppid()
    if owner == 1:
        return
    os.umask(0o077)
    with (runtime / "tv-airplay.lock").open("a") as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            return
        path = runtime / "tv-airplay.sock"
        path.unlink(missing_ok=True)
        receiver = AirPlay(runtime)
        actions = {b"status": receiver.status, b"start": receiver.start, b"stop": receiver.stop}
        running = True

        def finish(*_):
            nonlocal running
            running = False

        signal.signal(signal.SIGTERM, finish)
        signal.signal(signal.SIGHUP, finish)
        with socket.socket(socket.AF_UNIX) as server:
            server.bind(str(path))
            server.listen()
            server.settimeout(0.5)
            try:
                while running and os.getppid() == owner:
                    try:
                        connection, _ = server.accept()
                    except TimeoutError:
                        continue
                    with connection:
                        connection.settimeout(0.5)
                        try:
                            with connection.makefile("rb") as request:
                                action = actions.get(request.readline(16).strip())
                            if action is not None:
                                connection.sendall(action().encode("ascii") + b"\n")
                        except OSError:
                            pass
            finally:
                receiver.stop()
                path.unlink(missing_ok=True)


if __name__ == "__main__":
    main()
PYEOF
chmod 755 /usr/local/bin/tv-airplay-session

cat > /usr/local/bin/tv-build-limusic << 'EOF'
#!/usr/bin/env bash
# Build the native beta and its login companion as the TV account.
set -euo pipefail
[[ $EUID != 0 && $(uname -m) == aarch64 && $(getconf LONG_BIT) == 64 ]] || {
    echo "Build LiMusic from the non-root TV account on a 64-bit ARM DietPi installation."
    exit 1
}
umask 077
base="$HOME/.cache/tv-limusic"
mkdir -p "$base"
cd "$base"
exec 9>build.lock
flock -n 9 || { echo "LiMusic is already building. See $base/build.log."; exit 1; }
exec > >(tee build.log) 2>&1

phase="checking build requirements"
cleanup_dir=
finish() {
    local status=$?
    if (( status != 0 )); then
        printf 'LiMusic failed while %s (exit %s).\n' "$phase" "$status"
        printf 'Full build log: %s/build.log\n' "$base"
    fi
    [[ -z "$cleanup_dir" ]] || rm -rf -- "$cleanup_dir"
}
trap finish EXIT

rev=6b202168b2332ae38d9177e07cef9500eabc2a0d
toolchain=1.100.1
printf 'LiMusic Native beta.3 (%s), ARM64, Rust %s\n' "$rev" "$toolchain"
awk '/^(MemTotal|MemAvailable|SwapTotal|SwapFree):/' /proc/meminfo
df -h "$base"
if ! command -v ld.lld >/dev/null; then
    echo "Missing LLVM linker (Debian package lld). Install LiMusic dependencies from Options → Apps, then retry."
    exit 1
fi
if ! pkg-config --print-errors --exists \
    gtk+-3.0 webkit2gtk-4.1 openssl dbus-1 mpv xkbcommon xkbcommon-x11 wayland-client fontconfig freetype2; then
    echo "Missing build libraries. Install LiMusic dependencies from Options → Apps, then retry."
    exit 1
fi

phase="preparing the pinned Rust toolchain"
export RUSTUP_HOME="$base/rust" CARGO_HOME="$base/cargo" PATH="$base/cargo/bin:$PATH"
if [[ ! -x "$CARGO_HOME/bin/rustup" ]]; then
    curl -fsSL --retry 2 https://static.rust-lang.org/rustup/archive/1.28.2/aarch64-unknown-linux-gnu/rustup-init -o rustup-init
    echo "e3853c5a252fca15252d07cb23a1bdd9377a8c6f3efa01531109281ae47f841c  rustup-init" | sha256sum -c -
    chmod 700 rustup-init
    ./rustup-init -y --profile minimal --no-modify-path --default-toolchain none
fi
if ! rustup run "$toolchain" rustc --version; then
    rustup toolchain install "$toolchain" --profile minimal --no-self-update
fi
export RUSTUP_TOOLCHAIN="$toolchain"

phase="verifying the pinned source"
if [[ ! -d "$rev/.git" ]]; then
    cleanup_dir=$(mktemp -d "$base/source.XXXXXXXX")
    git clone --depth 1 -b native-v2.0.0-beta.3 https://github.com/SimoHypers/limusic.git "$cleanup_dir"
    [[ $(git -C "$cleanup_dir" rev-parse HEAD) == "$rev" ]] || { echo "Unexpected LiMusic revision"; exit 1; }
    mv -T -- "$cleanup_dir" "$rev"
    cleanup_dir=
fi
cd "$rev"
[[ $(git rev-parse HEAD) == "$rev" ]] || { echo "Unexpected LiMusic revision"; exit 1; }

# Separate lockfiles, shared output directory. A single job, smaller codegen units,
# no local ThinLTO, and LLVM's linker reduce peak memory on small Pis.
export CARGO_TARGET_DIR="$PWD/target"
export CARGO_PROFILE_RELEASE_LTO=off CARGO_PROFILE_RELEASE_OPT_LEVEL=1 CARGO_PROFILE_RELEASE_CODEGEN_UNITS=16
phase="building the login companion"
echo "Building LiMusic login companion…"
cargo rustc --locked --release --jobs 1 --bin limusic-login -p limusic-login -- -C link-arg=-fuse-ld=lld
phase="building the native player"
echo "Building LiMusic Native (GPUI and prebuilt ARM64 V8; a cold build can take a long time)…"
(cd native && cargo rustc --locked --release --jobs 1 --bin limusic-native -- -C link-arg=-fuse-ld=lld) || {
    status=$?
    awk '/^(MemAvailable|SwapFree):/' /proc/meminfo
    df -h "$base"
    echo "If a build process reported SIGKILL, check the kernel log for OOM."
    echo "For an OOM failure, close other apps or enable administrator-managed swap before retrying."
    exit "$status"
}

phase="checking the built binaries"
dest="$HOME/.local/lib/tv-limusic"
mkdir -p "$dest"
cleanup_dir=$(mktemp -d "$dest/.build.XXXXXXXX")
install -m755 "$CARGO_TARGET_DIR"/release/limusic-{login,native} "$cleanup_dir/"
"$cleanup_dir/limusic-native" --self-check
# With no cookie on stdin, the companion's refresh path exits 3 before opening GTK.
login_status=0
"$cleanup_dir/limusic-login" --refresh </dev/null || login_status=$?
if (( login_status != 3 )); then
    printf 'LiMusic login companion did not pass its startup check (exit %s, expected 3).\n' "$login_status"
    exit 1
fi

phase="installing the checked binaries"
# Keep running binaries intact and publish the player only after its companion.
mv -fT -- "$cleanup_dir/limusic-login" "$dest/limusic-login"
mv -fT -- "$cleanup_dir/limusic-native" "$dest/limusic-native"
echo "LiMusic was built and installed. Launch it to verify the TV display and playback."
EOF
chmod 755 /usr/local/bin/tv-build-limusic

cat > /usr/local/bin/tv-bluetooth << 'PYEOF'
#!/usr/bin/python3
import json
import math
import os
import signal
import socket
import subprocess
import sys
import time
import tkinter as tk
import dbus
import dbus.service
from dbus.mainloop.glib import DBusGMainLoop
from gi.repository import GLib
sys.path.insert(0, "/usr/local/lib")
from tv_surface import Deck

AIRPLAY_NAME = "TV AirPlay"
BLUEZ = "org.bluez"
AGENT = "org.bluez.Agent1"
PATH = "/org/dietpitv/Pairing"
ADAPTER = "org.bluez.Adapter1"
DEVICE = "org.bluez.Device1"
PROPS = "org.freedesktop.DBus.Properties"
PAIRING_SECONDS = 90
AUDIO_SERVICES = {
    f"0000{service}-0000-1000-8000-00805f9b34fb"
    for service in ("110a", "110b", "110c", "110e", "110f")
}


def airplay_service(action):
    runtime = os.environ.get("XDG_RUNTIME_DIR", f"/run/user/{os.getuid()}")
    try:
        with socket.socket(socket.AF_UNIX) as connection:
            connection.settimeout(5)
            connection.connect(f"{runtime}/tv-airplay.sock")
            connection.sendall(action.encode("ascii") + b"\n")
            with connection.makefile("r", encoding="ascii") as reply:
                return reply.readline(20).strip() or "Unavailable"
    except OSError:
        return "Unavailable"


def airplay_playing():
    try:
        result = subprocess.run(
            ["/usr/bin/pactl", "--format=json", "list", "sink-inputs"],
            capture_output=True, text=True, timeout=1, check=True,
        )
        return any(
            stream.get("properties", {}).get("application.name") == AIRPLAY_NAME
            and stream.get("corked") is False
            for stream in json.loads(result.stdout)
        )
    except (OSError, ValueError, subprocess.SubprocessError):
        return False


class Rejected(dbus.DBusException):
    _dbus_error_name = "org.bluez.Error.Rejected"


class Agent(dbus.service.Object):
    def __init__(self, bus, screen, owner):
        super().__init__(bus, PATH)
        self.screen = screen
        self.owner = owner

    def check_sender(self, sender):
        if sender != self.owner:
            raise Rejected()

    @dbus.service.method(AGENT, in_signature="ou", out_signature="",
                         async_callbacks=("accept", "reject"), sender_keyword="sender")
    def RequestConfirmation(self, device, passkey, accept, reject, sender):
        self.check_sender(sender)
        self.screen.ask(device, f"{int(passkey):06d}", accept, reject)

    @dbus.service.method(AGENT, in_signature="o", out_signature="",
                         async_callbacks=("accept", "reject"), sender_keyword="sender")
    def RequestAuthorization(self, device, accept, reject, sender):
        self.check_sender(sender)
        self.screen.ask(device, None, accept, reject)

    @dbus.service.method(AGENT, in_signature="os", out_signature="", sender_keyword="sender")
    def AuthorizeService(self, device, uuid, sender):
        self.check_sender(sender)
        if (not self.screen.pairing() or device != self.screen.approved
                or uuid.lower() not in AUDIO_SERVICES):
            raise Rejected()

    @dbus.service.method(AGENT, in_signature="", out_signature="", sender_keyword="sender")
    def Cancel(self, sender):
        self.check_sender(sender)
        self.screen.reject_pending()
        self.screen.approved = None
        self.screen.notice = "Pairing canceled. You can try again from your phone."
        self.screen.draw()

    @dbus.service.method(AGENT, in_signature="", out_signature="", sender_keyword="sender")
    def Release(self, sender):
        self.check_sender(sender)
        self.screen.registered = False
        self.screen.deadline = 0
        self.screen.reject_pending()
        self.screen.notice = "Pairing ended. Select Pair a phone to try again."
        self.screen.after_idle(self.screen.stop_and_draw)


class Receiver(tk.Tk):
    def __init__(self):
        super().__init__()
        self.attributes("-fullscreen", True)
        self.deck = Deck(self, "Phone Audio")
        self.pending = self.approved = self.adapter = self.agent = None
        self.registered = False
        self.deadline = self.index = self.next_refresh = 0
        self.devices = {}
        self.last_view = None
        self.notice = ""
        self.airplay_page = False
        self.airplay_notice = ""
        self.airplay_state = ""
        self.next_airplay_refresh = 0
        self.bind("<Escape>", self.back)
        self.bind("<Return>", self.select)
        for key in ("Up", "Down", "Left", "Right"):
            self.bind(f"<{key}>", self.move)
        self.protocol("WM_DELETE_WINDOW", self.close)
        signal.signal(signal.SIGTERM, lambda *_: self.after_idle(self.close))
        self.init_bluetooth()
        self.tick()

    def init_bluetooth(self):
        try:
            self.bus = dbus.SystemBus()
            self.owner = self.bus.get_name_owner(BLUEZ)
            self.manager = dbus.Interface(self.bus.get_object(self.owner, "/org/bluez"), "org.bluez.AgentManager1")
            self.objects = dbus.Interface(self.bus.get_object(self.owner, "/"), "org.freedesktop.DBus.ObjectManager")
            objects = self.objects.GetManagedObjects(timeout=2)
            self.path = next(iter(sorted(p for p, obj in objects.items() if ADAPTER in obj)))
            self.name = str(objects[self.path][ADAPTER]["Alias"])
            self.adapter = dbus.Interface(self.bus.get_object(self.owner, self.path), PROPS)
            self.refresh_devices(objects)
        except (StopIteration, dbus.DBusException) as exc:
            self.unavailable(exc)

    def unavailable(self, error):
        self.stop()
        self.adapter = None
        print(f"Bluetooth adapter unavailable: {error}", file=sys.stderr)
        self.draw()

    def refresh_devices(self, objects):
        self.devices = {
            path: obj[DEVICE] for path, obj in objects.items()
            if DEVICE in obj and obj[DEVICE].get("Adapter") == self.path
        }

    def pairing(self):
        return time.monotonic() < self.deadline

    def ask(self, device, code, accept, reject):
        if (not self.pairing() or self.pending or self.approved
                or not device.startswith(self.path + "/dev_")):
            reject(Rejected())
            return
        self.pending = device, code, accept, reject
        self.index = 0
        self.draw()

    def reject_pending(self):
        if self.pending:
            _, _, _, reject = self.pending
            self.pending = None
            reject(Rejected())
        self.index = 0

    def stop(self):
        self.deadline = 0
        self.reject_pending()
        self.approved = None
        if self.agent:
            for key in ("Discoverable", "Pairable"):
                try:
                    self.adapter.Set(ADAPTER, key, dbus.Boolean(False), timeout=2)
                except dbus.DBusException as exc:
                    print(f"Could not turn off Bluetooth {key.lower()}: {exc}", file=sys.stderr)
            try:
                if self.registered:
                    self.manager.UnregisterAgent(PATH, timeout=2)
            except dbus.DBusException as exc:
                print(f"Could not unregister Bluetooth agent: {exc}", file=sys.stderr)
            finally:
                self.agent.remove_from_connection()
                self.agent = None
                self.registered = False

    def stop_and_draw(self):
        self.stop()
        self.draw()

    def start_pairing(self):
        self.adapter.Set(ADAPTER, "Powered", dbus.Boolean(True), timeout=3)
        self.agent = Agent(self.bus, self, self.owner)
        self.manager.RegisterAgent(PATH, "DisplayYesNo", timeout=2)
        self.registered = True
        self.manager.RequestDefaultAgent(PATH, timeout=2)
        for key in ("Pairable", "Discoverable"):
            self.adapter.Set(ADAPTER, key, dbus.Boolean(False), timeout=2)
            self.adapter.Set(ADAPTER, key + "Timeout", dbus.UInt32(PAIRING_SECONDS), timeout=2)
        self.deadline = time.monotonic() + PAIRING_SECONDS
        for key in ("Pairable", "Discoverable"):
            self.adapter.Set(ADAPTER, key, dbus.Boolean(True), timeout=2)
        self.notice = ""

    def select(self, event):
        if self.airplay_page:
            if self.index:
                self.back(event)
            else:
                self.toggle_airplay()
            return
        try:
            if self.deadline and not self.pairing():
                self.notice = "Pairing timed out. Select Pair a phone to try again."
                self.stop()
            elif self.pending:
                device, _, yes, no = self.pending
                self.pending = None
                if self.index:
                    self.approved = device
                    self.next_refresh = 0
                    yes()
                else:
                    self.notice = "Pairing request declined."
                    no(Rejected())
                self.index = 0
            elif self.deadline and self.index:
                self.close()
                return
            elif self.deadline:
                self.stop()
                self.notice = "Pairing stopped."
            elif self.adapter and not self.index:
                self.start_pairing()
            elif self.index == int(bool(self.adapter)):
                self.open_airplay()
            else:
                self.close()
                return
        except dbus.DBusException as exc:
            print(f"Could not start Bluetooth pairing: {exc}", file=sys.stderr)
            self.notice = "Could not start pairing. Check Bluetooth power and try again."
            self.stop()
        self.draw()

    def tick(self):
        context = GLib.MainContext.default()
        while context.pending():
            context.iteration(False)
        now = time.monotonic()
        if self.airplay_page and now >= self.next_airplay_refresh:
            self.refresh_airplay()
        if self.deadline and not self.pairing():
            self.notice = "Pairing timed out. Select Pair a phone to try again."
            self.stop()
        if self.adapter and now >= self.next_refresh:
            self.next_refresh = now + 1
            try:
                self.refresh_devices(self.objects.GetManagedObjects(timeout=2))
            except dbus.DBusException as exc:
                self.unavailable(exc)
            else:
                self.finish_pairing()
        self.draw()
        self.after(200, self.tick)

    def finish_pairing(self):
        if not self.approved or not self.pairing():
            return
        properties = self.devices.get(self.approved, {})
        if not properties.get("Bonded", properties.get("Paired", False)):
            return
        try:
            device = dbus.Interface(self.bus.get_object(self.owner, self.approved), PROPS)
            device.Set(DEVICE, "Trusted", dbus.Boolean(True), timeout=2)
            self.notice = "Paired. Select this TV as the media audio output on your phone."
        except dbus.DBusException as exc:
            print(f"Could not trust paired phone: {exc}", file=sys.stderr)
            self.notice = "Paired, but automatic reconnect could not be enabled."
        self.stop()

    def show(self, rows, heading, detail):
        view = (rows, self.index, heading, detail)
        if view != self.last_view:
            self.deck.show(*view)
            self.last_view = view

    def draw(self):
        if self.airplay_page:
            self.draw_airplay()
            return
        if not self.adapter:
            self.show([("AirPlay over Wi-Fi", "›"), ("Done", "")], "Bluetooth unavailable",
                      "Install Bluetooth Audio in Options → Apps, or use AirPlay over the local network.")
            return
        if self.pending:
            device, code, _, _ = self.pending
            name = self.devices.get(device, {}).get("Alias", "your phone")
            heading = f"Confirm code {code}" if code else "Confirm pairing"
            detail = (f"Pairing request from {name}.\n\n"
                      + ("Accept only if the same code appears on your phone."
                         if code else "No code was provided. Accept only if you just started pairing on your phone."))
            self.show([("Reject", ""), ("Accept", "")], heading, detail)
            return
        seconds = max(0, math.ceil(self.deadline - time.monotonic()))
        if self.deadline:
            detail = ("Finish pairing on your phone." if self.approved else
                      f"Choose {self.name} in your phone’s Bluetooth settings.")
            heading = "Pairing…" if self.approved else "Ready to pair"
            self.show([("Stop pairing", f"{seconds} s"), ("Done", "")], heading,
                      f"{self.notice}\n\n{detail}" if self.notice else detail)
            return
        connected = [str(device.get("Alias", "Phone")) for device in self.devices.values()
                     if device.get("Connected") and device.get("Trusted")]
        if connected:
            detail = "Connected: " + ", ".join(connected)
        else:
            detail = self.notice or "Use Pair a phone to connect a device and play its audio through this TV."
        self.show([("Pair a phone", "›"), ("AirPlay over Wi-Fi", "›"), ("Done", "")], self.name, detail)

    def open_airplay(self):
        self.airplay_page = True
        self.index = 0
        self.airplay_notice = ""
        self.refresh_airplay()

    def refresh_airplay(self):
        self.next_airplay_refresh = time.monotonic() + 2
        state = airplay_service("status")
        self.airplay_state = "Playing" if state == "On" and airplay_playing() else state

    def toggle_airplay(self):
        if self.airplay_state == "Unavailable":
            return
        stopping = self.airplay_state in ("On", "Playing")
        self.airplay_state = airplay_service("stop" if stopping else "start")
        if self.airplay_state == "Conflict":
            self.airplay_notice = "The system Shairport Sync service is already running."
        elif self.airplay_state in ("Failed", "Unavailable"):
            verb = "stop" if stopping else "start"
            self.airplay_notice = f"Could not {verb} AirPlay. Check the TV session and try again."
        else:
            self.airplay_notice = ""
        self.draw()

    def draw_airplay(self):
        on = self.airplay_state in ("On", "Playing")
        label = "Turn AirPlay off" if on else "Turn AirPlay on"
        detail = (
            f"On a phone or computer on the same local network, open the AirPlay audio picker "
            f"and choose {AIRPLAY_NAME}. On iPhone or iPad, use Control Centre → Now Playing.\n\n"
            "Android needs an AirPlay-capable sender app. Turn AirPlay off when finished."
        )
        if self.airplay_state == "Unavailable":
            label = "AirPlay unavailable"
            detail = "Restart the TV session after installing or updating the AirPlay receiver.\n\n" + detail
        if self.airplay_notice:
            detail = f"{self.airplay_notice}\n\n{detail}"
        self.show([(label, self.airplay_state), ("Back", "")], "AirPlay over Wi-Fi", detail)

    def move(self, event):
        count = len(self.last_view[0])
        step = -1 if event.keysym in ("Up", "Left") else 1
        self.index = (self.index + step) % count
        self.draw()

    def back(self, event):
        if self.airplay_page:
            self.airplay_page = False
            self.index = int(bool(self.adapter))
            self.draw()
        elif self.pending or self.deadline:
            self.notice = "Pairing stopped."
            self.stop_and_draw()
        else:
            self.close()

    def close(self):
        try:
            if self.adapter:
                self.stop()
        finally:
            self.destroy()


if __name__ == "__main__":
    DBusGMainLoop(set_as_default=True)
    Receiver().mainloop()
PYEOF
chmod 755 /usr/local/bin/tv-bluetooth
