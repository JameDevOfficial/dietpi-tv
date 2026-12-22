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

cat > /usr/local/bin/tv-build-limusic << 'EOF'
#!/usr/bin/env bash
# Build the native beta and its login companion as the TV account.
set -euo pipefail
[[ $EUID != 0 && $(uname -m) == aarch64 ]] || { echo "Use a non-root ARM64 TV session."; exit 1; }
umask 077
base="$HOME/.cache/tv-limusic"
mkdir -p "$base"
cd "$base"
exec 9>build.lock
flock -n 9 || { echo "LiMusic is already building."; exit 1; }
exec > >(tee build.log) 2>&1
export RUSTUP_HOME="$base/rust" CARGO_HOME="$base/cargo" PATH="$base/cargo/bin:$PATH"
export CARGO_BUILD_JOBS=1 CARGO_PROFILE_RELEASE_LTO=false CARGO_PROFILE_RELEASE_OPT_LEVEL=1
if [[ ! -x "$CARGO_HOME/bin/rustup" ]]; then
    curl -fsSL --retry 2 https://static.rust-lang.org/rustup/archive/1.28.2/aarch64-unknown-linux-gnu/rustup-init -o rustup-init
    echo "e3853c5a252fca15252d07cb23a1bdd9377a8c6f3efa01531109281ae47f841c  rustup-init" | sha256sum -c -
    chmod 700 rustup-init
    ./rustup-init -y --profile minimal --no-modify-path --default-toolchain none
fi
if ! rustup run stable rustc --version; then
    rustup toolchain install stable --profile minimal
fi
export RUSTUP_TOOLCHAIN=stable
rev=6b202168b2332ae38d9177e07cef9500eabc2a0d
if [[ ! -d "$rev/.git" ]]; then
    clone=$(mktemp -d "$base/source.XXXXXXXX")
    trap 'rm -rf -- "$clone"' EXIT
    git clone --depth 1 -b native-v2.0.0-beta.3 https://github.com/SimoHypers/limusic.git "$clone"
    [[ $(git -C "$clone" rev-parse HEAD) == "$rev" ]] || { echo "Unexpected LiMusic revision"; exit 1; }
    mv -T -- "$clone" "$rev"
    trap - EXIT
fi
cd "$rev"
[[ $(git rev-parse HEAD) == "$rev" ]] || { echo "Unexpected LiMusic revision"; exit 1; }
export CARGO_TARGET_DIR="$PWD/target"
cargo build --locked --release -p limusic-login
(cd native && cargo build --locked --release)
target/release/limusic-native --self-check
dest="$HOME/.local/lib/tv-limusic"
mkdir -p "$dest"
stage=$(mktemp -d "$dest/.build.XXXXXXXX")
trap 'rm -rf -- "$stage"' EXIT
install -m755 target/release/limusic-{login,native} "$stage/"
# Keep running binaries intact and publish the player only after its companion.
mv -fT -- "$stage/limusic-login" "$dest/limusic-login"
mv -fT -- "$stage/limusic-native" "$dest/limusic-native"
EOF
chmod 755 /usr/local/bin/tv-build-limusic

cat > /usr/local/bin/tv-bluetooth << 'PYEOF'
#!/usr/bin/python3
import math
import signal
import sys
import time
import tkinter as tk
import dbus
import dbus.service
from dbus.mainloop.glib import DBusGMainLoop
from gi.repository import GLib
sys.path.insert(0, "/usr/local/lib")
from tv_surface import Deck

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
        self.deck = Deck(self, "Bluetooth Audio")
        self.pending = self.approved = self.adapter = self.agent = None
        self.registered = False
        self.deadline = self.index = self.next_refresh = 0
        self.devices = {}
        self.last_view = None
        self.notice = ""
        self.bind("<Escape>", self.back)
        self.bind("<Return>", self.select)
        for key in ("Up", "Down", "Left", "Right"):
            self.bind(f"<{key}>", self.move)
        self.protocol("WM_DELETE_WINDOW", self.close)
        signal.signal(signal.SIGTERM, lambda *_: self.after_idle(self.close))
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
        self.tick()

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
        if not self.adapter:
            self.destroy()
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
            elif self.index:
                self.close()
                return
            elif self.deadline:
                self.stop()
                self.notice = "Pairing stopped."
            else:
                self.start_pairing()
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
        if not self.adapter:
            self.show([("Close", "")], "Bluetooth unavailable",
                      "Check that the Bluetooth adapter and receiver service are running.")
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
        self.show([("Pair a phone", "›"), ("Done", "")], self.name, detail)

    def move(self, event):
        if self.adapter:
            self.index = 1-self.index
            self.draw()

    def back(self, event):
        if self.pending or self.deadline:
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
