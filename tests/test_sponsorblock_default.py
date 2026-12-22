import json
import re
import tempfile
import types
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SOURCE = (ROOT / "modules" / "launchers.sh").read_text()
PAYLOAD = re.search(
    r"cat > /usr/local/bin/tv-vacuumtube-sponsorblock-default << 'PYEOF'\n(.*?)\nPYEOF",
    SOURCE,
    re.DOTALL,
)
if PAYLOAD is None:
    raise RuntimeError("Could not locate the SponsorBlock default helper heredoc")

HELPER = types.ModuleType("sponsorblock_default_test")
exec(
    compile(PAYLOAD.group(1), "tv-vacuumtube-sponsorblock-default", "exec"),
    HELPER.__dict__,
)


class SponsorBlockDefaultTests(unittest.TestCase):
    def test_new_config_enables_sponsorblock(self):
        with tempfile.TemporaryDirectory() as temporary_directory:
            config_directory = Path(temporary_directory) / "VacuumTube"

            changed = HELPER.configure_sponsorblock_default(config_directory)

            config_path = config_directory / "config.json"
            self.assertTrue(changed)
            self.assertEqual(
                json.loads(config_path.read_text(encoding="utf-8")),
                {"sponsorblock": True},
            )

    def test_existing_true_and_false_values_and_other_settings_are_preserved(self):
        for sponsorblock in (True, False):
            with self.subTest(sponsorblock=sponsorblock):
                with tempfile.TemporaryDirectory() as temporary_directory:
                    config_directory = Path(temporary_directory) / "VacuumTube"
                    config_directory.mkdir()
                    config_path = config_directory / "config.json"
                    original = (
                        json.dumps(
                            {
                                "sponsorblock": sponsorblock,
                                "volume": 0.65,
                                "nested": {"theme": "dark"},
                            },
                            indent=2,
                        )
                        + "\n"
                    )
                    config_path.write_text(original, encoding="utf-8")

                    changed = HELPER.configure_sponsorblock_default(config_directory)

                    self.assertFalse(changed)
                    self.assertEqual(config_path.read_text(encoding="utf-8"), original)

    def test_legacy_state_file_gets_default_without_creating_config(self):
        with tempfile.TemporaryDirectory() as temporary_directory:
            config_directory = Path(temporary_directory) / "VacuumTube"
            config_directory.mkdir()
            state_path = config_directory / "state.json"
            state_path.write_text('{"volume": 0.5}\n', encoding="utf-8")

            changed = HELPER.configure_sponsorblock_default(config_directory)

            self.assertTrue(changed)
            self.assertEqual(
                json.loads(state_path.read_text(encoding="utf-8")),
                {"volume": 0.5, "sponsorblock": True},
            )
            self.assertFalse((config_directory / "config.json").exists())

    def test_malformed_and_non_object_configs_are_left_untouched(self):
        for contents in ("{not json", "[1, 2, 3]\n"):
            with self.subTest(contents=contents):
                with tempfile.TemporaryDirectory() as temporary_directory:
                    config_directory = Path(temporary_directory) / "VacuumTube"
                    config_directory.mkdir()
                    config_path = config_directory / "config.json"
                    config_path.write_text(contents, encoding="utf-8")

                    changed = HELPER.configure_sponsorblock_default(config_directory)

                    self.assertFalse(changed)
                    self.assertEqual(config_path.read_text(encoding="utf-8"), contents)
                    self.assertEqual(list(config_directory.iterdir()), [config_path])

    def test_non_finite_numbers_are_left_untouched_in_current_and_legacy_files(self):
        for filename in ("config.json", "state.json"):
            for contents in ('{"value": NaN}\n', '{"value": 1e400}\n'):
                with self.subTest(filename=filename, contents=contents):
                    with tempfile.TemporaryDirectory() as temporary_directory:
                        config_directory = Path(temporary_directory) / "VacuumTube"
                        config_directory.mkdir()
                        config_path = config_directory / filename
                        config_path.write_text(contents, encoding="utf-8")

                        changed = HELPER.configure_sponsorblock_default(
                            config_directory
                        )

                        self.assertFalse(changed)
                        self.assertEqual(
                            config_path.read_text(encoding="utf-8"), contents
                        )
                        self.assertEqual(
                            list(config_directory.iterdir()), [config_path]
                        )

    def test_both_current_and_legacy_files_are_left_unchanged(self):
        with tempfile.TemporaryDirectory() as temporary_directory:
            config_directory = Path(temporary_directory) / "VacuumTube"
            config_directory.mkdir()
            config_path = config_directory / "config.json"
            state_path = config_directory / "state.json"
            config_contents = '{"volume": 0.5}\n'
            state_contents = '{"volume": 0.4}\n'
            config_path.write_text(config_contents, encoding="utf-8")
            state_path.write_text(state_contents, encoding="utf-8")

            changed = HELPER.configure_sponsorblock_default(config_directory)

            self.assertFalse(changed)
            self.assertEqual(config_path.read_text(encoding="utf-8"), config_contents)
            self.assertEqual(state_path.read_text(encoding="utf-8"), state_contents)

    def test_symlinked_config_is_not_replaced_or_modified(self):
        with tempfile.TemporaryDirectory() as temporary_directory:
            config_directory = Path(temporary_directory) / "VacuumTube"
            config_directory.mkdir()
            external_config = Path(temporary_directory) / "external-config.json"
            external_contents = '{"volume": 0.5}\n'
            external_config.write_text(external_contents, encoding="utf-8")
            config_path = config_directory / "config.json"
            config_path.symlink_to(external_config)

            changed = HELPER.configure_sponsorblock_default(config_directory)

            self.assertFalse(changed)
            self.assertTrue(config_path.is_symlink())
            self.assertEqual(
                external_config.read_text(encoding="utf-8"), external_contents
            )


if __name__ == "__main__":
    unittest.main()
