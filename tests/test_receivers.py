import re
import sys
import types
import unittest
from pathlib import Path
from unittest.mock import Mock, call, patch


MODULES = Path(__file__).resolve().parents[1] / "modules"
ADAPTER_PATH = "/org/bluez/hci0"
PHONE = f"{ADAPTER_PATH}/dev_12_34_56_78_9A_BC"
BLUEZ_OWNER = ":1.2"


def heredoc(module, path):
    source = (MODULES / module).read_text()
    match = re.search(
        rf"^cat > {re.escape(path)} << '(\w+)'\n(.*?)^\1$",
        source, re.MULTILINE | re.DOTALL,
    )
    if not match:
        raise AssertionError(f"Missing generated file {path} in {module}")
    return match.group(2)


def load_pairing():
    class DBusException(Exception):
        pass

    class ServiceObject:
        def __init__(self, bus, path):
            pass

    dbus = types.ModuleType("dbus")
    dbus.DBusException = DBusException
    dbus.Boolean = bool
    dbus.UInt32 = int
    dbus.service = types.ModuleType("dbus.service")
    dbus.service.Object = ServiceObject
    dbus.service.method = lambda *args, **kwargs: lambda method: method
    source = heredoc("receivers.sh", "/usr/local/bin/tv-bluetooth")
    namespace = {"__name__": "pairing_test"}
    with patch.object(sys, "path", sys.path.copy()), patch.dict(sys.modules, {
        "dbus": dbus,
        "dbus.service": dbus.service,
        "dbus.mainloop.glib": types.SimpleNamespace(DBusGMainLoop=Mock()),
        "gi.repository": types.SimpleNamespace(GLib=Mock()),
        "tkinter": types.SimpleNamespace(Tk=object),
        "tv_surface": types.SimpleNamespace(Deck=Mock()),
    }):
        exec(compile(source, "tv-bluetooth", "exec"), namespace)
    return types.SimpleNamespace(**namespace)


PAIRING = load_pairing()


class PairingTests(unittest.TestCase):
    def setUp(self):
        self.screen = PAIRING.Receiver.__new__(PAIRING.Receiver)
        self.screen.path = ADAPTER_PATH
        self.screen.adapter = Mock()
        self.screen.manager = Mock()
        self.screen.bus = Mock()
        self.screen.owner = BLUEZ_OWNER
        self.screen.agent = Mock()
        self.screen.pending = self.screen.approved = None
        self.screen.registered = True
        self.screen.index = 0
        self.screen.deadline = 190
        self.screen.draw = Mock()
        self.screen.devices = {}
        self.clock = patch.object(PAIRING.time, "monotonic", return_value=100)
        self.clock.start()
        self.addCleanup(self.clock.stop)
        self.accept = Mock()
        self.reject = Mock()

    def test_requires_an_active_pairing_window_and_matching_adapter(self):
        self.screen.ask("/org/bluez/hci1/dev_12_34", "123456", self.accept, self.reject)
        self.screen.deadline = 100
        self.screen.ask(PHONE, "123456", self.accept, self.reject)
        self.assertEqual(self.reject.call_count, 2)
        self.assertIsNone(self.screen.pending)

    def test_pending_confirmation_defaults_to_reject_and_cannot_be_replaced(self):
        self.screen.index = 1
        self.screen.ask(PHONE, "012345", self.accept, self.reject)
        other_reject = Mock()
        self.screen.ask(f"{ADAPTER_PATH}/dev_OTHER", "336677", Mock(), other_reject)
        other_reject.assert_called_once()
        self.assertEqual(self.screen.pending[:2], (PHONE, "012345"))
        self.assertEqual(self.screen.index, 0)
        self.screen.select(None)
        self.reject.assert_called_once()
        self.accept.assert_not_called()

    def test_cannot_accept_after_expiry_even_if_prompt_is_visible(self):
        self.screen.ask(PHONE, "123456", self.accept, self.reject)
        self.screen.index = 1
        self.screen.deadline = 100
        self.screen.select(None)
        self.accept.assert_not_called()
        self.reject.assert_called_once()
        self.assertIsNone(self.screen.approved)
        self.screen.manager.UnregisterAgent.assert_called_once()

    def test_audio_authorization_requires_bluez_owner_approved_device_and_exact_uuid(self):
        agent = PAIRING.Agent(self.screen.bus, self.screen, BLUEZ_OWNER)
        with self.assertRaises(PAIRING.Rejected):
            agent.RequestConfirmation(PHONE, 123456, self.accept, self.reject, ":1.999")
        self.assertIsNone(self.screen.pending)
        agent.RequestConfirmation(PHONE, 42, self.accept, self.reject, BLUEZ_OWNER)
        self.assertEqual(self.screen.pending[1], "000042")
        self.screen.index = 1
        self.screen.select(None)
        self.accept.assert_called_once()
        sink = "0000110B-0000-1000-8000-00805f9b34fb"
        agent.AuthorizeService(PHONE, sink, BLUEZ_OWNER)
        for device, uuid, owner in (
            (PHONE, "0000110b-eeee-ffff-1111-222222222222", BLUEZ_OWNER),
            (PHONE, sink, ":1.999"),
            (f"{ADAPTER_PATH}/dev_OTHER", sink, BLUEZ_OWNER),
        ):
            with self.assertRaises(PAIRING.Rejected):
                agent.AuthorizeService(device, uuid, owner)

    def test_trust_waits_for_bonding(self):
        self.screen.approved = PHONE
        self.screen.devices[PHONE] = {"Paired": True, "Bonded": False}
        props = Mock()
        with patch.object(PAIRING.dbus, "Interface", return_value=props, create=True):
            self.screen.finish_pairing()
            props.Set.assert_not_called()
            self.screen.devices[PHONE]["Bonded"] = True
            self.screen.finish_pairing()
            props.Set.assert_called_once_with(PAIRING.DEVICE, "Trusted", True, timeout=2)
        self.assertIsNone(self.screen.approved)
        self.assertEqual(self.screen.deadline, 0)

    def test_cleanup_disables_pairing_and_unexports_agent_even_after_dbus_errors(self):
        self.screen.ask(PHONE, None, self.accept, self.reject)
        agent = self.screen.agent
        self.screen.adapter.Set.side_effect = [PAIRING.dbus.DBusException(), None]
        self.screen.manager.UnregisterAgent.side_effect = PAIRING.dbus.DBusException()
        with patch.object(PAIRING.sys, "stderr"):
            self.screen.stop()
        self.reject.assert_called_once()
        self.assertEqual(self.screen.adapter.Set.call_args_list, [
            call(PAIRING.ADAPTER, "Discoverable", False, timeout=2),
            call(PAIRING.ADAPTER, "Pairable", False, timeout=2),
        ])
        agent.remove_from_connection.assert_called_once()
        self.assertIsNone(self.screen.agent)


if __name__ == "__main__":
    unittest.main()
