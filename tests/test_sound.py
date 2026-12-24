import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
import time
import types
import unittest
from unittest.mock import patch


SOURCE = Path(__file__).resolve().parents[1] / "modules" / "tv-session.sh"
AUDIO = re.search(
    r"cat > /usr/local/lib/tv_audio.py << 'PYEOF'\n(.*?)\nPYEOF", SOURCE.read_text(), re.S
).group(1)


def load_audio():
    module = types.ModuleType("tv_audio")
    exec(compile(AUDIO, str(SOURCE), "exec"), module.__dict__)
    return module


def graph_object(kind, id_, **info):
    return {"id": id_, "type": f"PipeWire:Interface:{kind}", "info": info}


class RoutingTests(unittest.TestCase):
    def setUp(self):
        self.audio = load_audio()
        self.graph = [
            graph_object("Port", 9, props={"node.name": self.audio.EQ}),
            graph_object("Node", 21, props={"node.name": self.audio.EQ}),
            graph_object("Node", 42, props={"node.name": self.audio.PLAYBACK}),
            graph_object("Node", 60, props={"node.name": "speaker"}),
            graph_object("Port", 70, props={"audio.channel": "FL"}),
            graph_object("Port", 71, props={"audio.channel": "FR"}),
            *(graph_object("Link", port + 10, **{
                "output-node-id": 42, "input-node-id": 60, "output-port-id": port,
                "state": "paused",
            }) for port in (70, 71)),
        ]

    def test_select_node_and_require_stereo_links(self):
        self.assertEqual(self.audio.node_id(self.graph, self.audio.EQ), 21)
        self.assertTrue(self.audio.linked_output(self.graph, "speaker"))
        self.assertFalse(self.audio.linked_output(self.graph[:-1], "speaker"))
        self.assertFalse(self.audio.linked_output(self.graph, self.audio.EQ))

    def test_move_only_app_playback_on_selected_sink(self):
        indices = {self.audio.EQ: 21, "speaker": 60, "other": 63}
        streams = [
            {"index": 81, "sink": 60, "properties": {"node.name": "media app"}},
            {"index": 42, "sink": 60, "properties": {}},
            {"index": 50, "sink": 60, "properties": {"node.name": self.audio.PLAYBACK}},
            {"index": 83, "sink": 63},
            {"index": 84, "sink": 21},
        ]
        with patch.object(self.audio, "objects", return_value=streams), patch.object(self.audio, "run") as run:
            self.audio.move_inputs("speaker", self.audio.EQ, indices, self.graph)
            run.assert_called_once_with("pactl", "move-sink-input", "81", self.audio.EQ)

    def test_automatic_prefers_usb_then_hdmi_then_analog_deterministically(self):
        sinks = [
            {"name": "alsa_output.pci.analog", "description": "Built-in Analog Stereo",
             "properties": {"device.bus": "pci", "device.api": "alsa",
                            "device.profile.name": "analog-stereo"}},
            {"name": "alsa_output.hdmi", "description": "HDMI Audio",
             "properties": {"device.api": "alsa", "api.alsa.path": "hdmi:0"}},
            {"name": "alsa_output.usb", "description": "USB DAC",
             "properties": {"device.bus": "usb", "device.api": "alsa"}},
            {"name": "tv.equalizer", "description": "TV sound", "properties": {}},
            {"name": "virtual", "description": "Virtual Analog", "properties": {}},
        ]
        with patch.object(self.audio, "objects", return_value=sinks):
            self.assertEqual(self.audio.outputs(), [
                "alsa_output.usb", "alsa_output.hdmi", "alsa_output.pci.analog"
            ])
            self.assertEqual(self.audio.physical_sink(self.audio.outputs(), "auto"), "alsa_output.usb")

    def test_graph_uses_resolved_runtime_target_without_changing_preference(self):
        persisted = {"bass": 0, "treble": 0, "output": ""}
        runtime = dict(persisted, output="alsa_output.usb")
        generated = self.audio.graph(runtime)
        playback = generated["context.modules"][-1]["args"]["playback.props"]
        self.assertEqual(playback["target.object"], "alsa_output.usb")
        self.assertEqual(persisted["output"], "")

    def test_manual_preference_wins_and_missing_manual_falls_back(self):
        self.assertEqual(self.audio.physical_sink(["usb", "hdmi"], "hdmi"), "hdmi")
        self.assertEqual(self.audio.physical_sink(["usb", "hdmi"], "disconnected"), "usb")

    def test_expanded_bass_and_headroom_preserve_legacy_settings(self):
        with tempfile.TemporaryDirectory() as directory:
            self.audio.STATE = Path(directory) / "sound.json"
            self.audio.save(dict(bass=6, treble=3, output="test-speaker"))
            self.assertEqual(self.audio.settings(), dict(bass=6, treble=3, output="test-speaker"))
            with patch.object(self.audio, "node", return_value=21), patch.object(self.audio.subprocess, "run") as run:
                self.assertTrue(self.audio.adjust("bass", 20))
            self.assertEqual(self.audio.settings()["bass"], 12)
            self.assertIn('"bass:Gain" 12.0 "headroom:Gain 1" 0.25118864', run.call_args.args[0][-1])
        self.assertEqual(self.audio.tone_fraction("bass", -18), 0)
        self.assertEqual(self.audio.tone_fraction("bass", 12), 1)
        self.assertEqual(self.audio.headroom(dict(bass=-18, treble=0)), 1)


@unittest.skipUnless(os.environ.get("TV_TEST_PIPEWIRE") == "1", "enable isolated PipeWire test with TV_TEST_PIPEWIRE=1")
class IsolatedPipeWireTests(unittest.TestCase):
    def test_filter_moves_active_stream_and_preserves_output(self):
        required = ("pipewire", "pipewire-pulse", "wireplumber", "pw-cli", "pw-dump", "pactl", "pacat")
        if missing := [name for name in required if not shutil.which(name)]:
            self.skipTest("missing " + ", ".join(missing))

        with tempfile.TemporaryDirectory(prefix="tv-sound-") as directory:
            root = Path(directory)
            config = root / ".config"
            wp = config / "wireplumber/wireplumber.conf.d"
            pw = config / "pipewire/pipewire.conf.d"
            wp.mkdir(parents=True)
            pw.mkdir(parents=True)
            (wp / "99-test.conf").write_text("""
                wireplumber.profiles = { main = {
                    monitor.alsa = disabled
                    monitor.alsa-midi = disabled
                    monitor.bluez = disabled
                    monitor.bluez-midi = disabled
                    monitor.v4l2 = disabled
                    monitor.libcamera = disabled
                } }
            """)
            (pw / "99-test.conf").write_text("""
                context.objects = [
                    { factory = adapter args = {
                        factory.name = support.null-audio-sink
                        node.name = test-speakers
                        media.class = Audio/Sink
                        device.api = "alsa"
                        api.alsa.path = "hw:0,0"
                        audio.position = [ FL FR ]
                    } }
                    { factory = adapter args = {
                        factory.name = support.null-audio-sink
                        node.name = other-speakers
                        media.class = Audio/Sink
                        device.api = "alsa"
                        api.alsa.path = "hw:1,0"
                        audio.position = [ FL FR ]
                    } }
                ]
            """)
            script = root / "tv_audio.py"
            script.write_text(AUDIO)
            runtime = root / "run"
            runtime.mkdir(mode=0o700)
            env = dict(os.environ, HOME=directory, XDG_RUNTIME_DIR=str(runtime),
                       XDG_CONFIG_HOME=str(config), XDG_STATE_HOME=str(root / "state"),
                       PIPEWIRE_RUNTIME_DIR=str(runtime), PIPEWIRE_REMOTE="pipewire-0",
                       PULSE_SERVER=f"unix:{runtime}/pulse/native",
                       DBUS_SESSION_BUS_ADDRESS=f"unix:path={runtime}/absent",
                       DBUS_SYSTEM_BUS_ADDRESS=f"unix:path={runtime}/absent")
            processes = []

            def start(*args, **kwargs):
                proc = subprocess.Popen(args, env=env, stdout=subprocess.DEVNULL,
                                        stderr=subprocess.DEVNULL, **kwargs)
                processes.append(proc)
                return proc

            def run(*args):
                try:
                    return subprocess.check_output(args, env=env, text=True, timeout=3,
                                                   stderr=subprocess.DEVNULL).strip()
                except subprocess.CalledProcessError:
                    return ""

            def wait_for(check):
                deadline = time.monotonic() + 10
                while time.monotonic() < deadline:
                    if result := check():
                        return result
                    time.sleep(.1)
                self.fail(f"Timed out: {run('pactl', 'list', 'short', 'sinks')}; "
                          f"streams: {run('pactl', 'list', 'short', 'sink-inputs')}")

            try:
                start("pipewire")
                wait_for(lambda: (runtime / "pipewire-0").exists())
                start("wireplumber")
                start("pipewire-pulse")
                wait_for(lambda: "test-speakers" in run("pactl", "list", "short", "sinks"))
                run("pactl", "set-default-sink", "test-speakers")
                run("pactl", "set-sink-volume", "test-speakers", "37%", "52%")
                volume = run("pactl", "get-sink-volume", "test-speakers")
                self.assertIn("37%", volume)
                self.assertIn("52%", volume)
                state = config / "flex-launcher/sound.json"
                state.parent.mkdir(parents=True, exist_ok=True)
                state.write_text(json.dumps({"bass": 0, "treble": 0, "output": "test-speakers"}))
                source = start("pacat", "--playback", stdin=subprocess.PIPE)
                source.stdin.write(bytes(16384))
                source.stdin.flush()
                wait_for(lambda: run("pactl", "list", "short", "sink-inputs"))
                app_index = run("pactl", "list", "short", "sink-inputs").split()[0]
                supervisor = start(sys.executable, str(script))
                wait_for(lambda: run("pactl", "get-default-sink") == "tv.equalizer")
                audio = load_audio()
                with patch.object(audio, "run", side_effect=run), patch.dict(os.environ, env):
                    audio.STATE = state
                    indices = audio.sink_indices()
                    wait_for(lambda: audio.linked_output(audio.objects("pw-dump"), "test-speakers"))
                    graph = audio.objects("pw-dump")
                    self.assertTrue(audio.linked_output(graph, "test-speakers"))
                    self.assertFalse(audio.linked_output(graph, audio.EQ))

                    def app_sink():
                        return next((stream["sink"] for stream in audio.objects(
                            "pactl", "-f", "json", "list", "sink-inputs"
                        ) if str(stream["index"]) == app_index), None)

                    wait_for(lambda: app_sink() == indices[audio.EQ])
                    wait_for(lambda: audio.volume_sink() == "test-speakers")
                    self.assertEqual(run("pactl", "get-sink-volume", "test-speakers"), volume)
                    self.assertTrue(audio.adjust("bass", 3))
                    self.assertTrue(audio.adjust("treble", -2))
                    params = run("pw-cli", "enum-params", str(audio.node()), "Props")
                    self.assertRegex(params, r'"bass:Gain"\s+Float 3[.,]')
                    self.assertRegex(params, r'"treble:Gain"\s+Float -2[.,]')
                    audio.save({**audio.settings(), "output": "other-speakers"})
                    wait_for(lambda: audio.linked_output(audio.objects("pw-dump"), "other-speakers"))
                    wait_for(lambda: app_sink() == audio.sink_indices().get(audio.EQ))
                    wait_for(lambda: audio.volume_sink() == "other-speakers")
                    supervisor.terminate()
                    supervisor.wait(timeout=6)
                    self.assertEqual(run("pactl", "get-default-sink"), "other-speakers")
                    self.assertEqual(app_sink(), indices["other-speakers"])
                    self.assertEqual(json.loads(audio.STATE.read_text())["bass"], 3)
            finally:
                for proc in reversed(processes):
                    if proc.poll() is None:
                        proc.terminate()
                    try:
                        proc.wait(timeout=5)
                    except subprocess.TimeoutExpired:
                        proc.kill()
                        proc.wait()
                    if proc.stdin:
                        proc.stdin.close()


if __name__ == "__main__":
    unittest.main()
