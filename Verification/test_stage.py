"""Exercise staging safeguards in disposable directories without writes to Launch Services."""
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "Scripts"))
import stage_local as stage


class PluginRunnerTests(unittest.TestCase):
    def test_runner_is_required_for_new_packages_only(self):
        with tempfile.TemporaryDirectory() as box:
            bundle = Path(box)
            stage.check_runner(bundle, previous=True)
            with self.assertRaises(ValueError):
                stage.check_runner(bundle)
            runner = bundle / stage.RUNNER_PROGRAM
            runner.parent.mkdir(parents=True)
            runner.symlink_to("/usr/bin/true")
            with self.assertRaises(ValueError):
                stage.check_runner(bundle, previous=True)
            runner.unlink()
            runner.touch(mode=0o600)
            with self.assertRaises(ValueError):
                stage.check_runner(bundle)
            runner.chmod(0o700)
            with patch.object(stage.subprocess, "run") as verify, patch.object(stage, "entitlements") as rights:
                for bad in [{}, {"com.apple.security.app-sandbox": True, "com.apple.security.network.client": True}]:
                    rights.return_value = bad
                    with self.assertRaises(ValueError):
                        stage.check_runner(bundle)
                rights.return_value = {"com.apple.security.app-sandbox": True}
                stage.check_runner(bundle)
                verify.side_effect = stage.subprocess.CalledProcessError(1, "codesign")
                with self.assertRaises(stage.subprocess.CalledProcessError):
                    stage.check_runner(bundle)
            with patch.object(stage.subprocess, "check_output", return_value=str(runner)):
                self.assertTrue(stage.in_use(bundle))


class BackgroundTests(unittest.TestCase):
    def test_relative_agent_command_checks_executable(self):
        with tempfile.TemporaryDirectory() as box:
            bundle = Path(box) / "BarSpace.app"
            agent = bundle / "Contents/MacOS/栏间网络统计"
            agent.parent.mkdir(parents=True)
            agent.touch()
            with patch.object(stage.subprocess, "check_output", return_value="Contents/MacOS/栏间网络统计\n"), \
                    patch.object(stage.subprocess, "run") as probe:
                probe.return_value.returncode = 0
                self.assertTrue(stage.in_use(bundle))
                self.assertEqual(probe.call_args.args[0][-1], str(agent))
                probe.return_value.returncode = 1
                probe.return_value.stderr = b""
                self.assertFalse(stage.in_use(bundle))

    def test_running_usage_agent_blocks_replacement(self):
        bundle = Path("/fixture/BarSpace.app")
        agent = str(bundle / "Contents/MacOS/栏间网络统计")
        with patch.object(stage.subprocess, "check_output", return_value=agent + "\n"):
            self.assertTrue(stage.in_use(bundle))
            self.assertFalse(stage.in_use(Path("/other/BarSpace.app")))


class StageTests(unittest.TestCase):
    def setUp(self):
        box = tempfile.TemporaryDirectory(prefix="BarSpace-Staging-")
        self.addCleanup(box.cleanup)
        self.base = Path(box.name).resolve()
        self.cache = self.base / "Generated"
        self.products = self.base / "Trial"
        self.products.mkdir()
        self.source = self.cache / "Release/BarSpace.app"
        self.source.mkdir(parents=True)
        (self.source / "fixture").write_text("new")
        self.trial = self.products / "BarSpace.app"
        self.trial.mkdir()
        (self.trial / "fixture").write_text("old")
        self.marker = self.products / ".barspace-local"
        self.marker.write_bytes(stage.MARKER)
        paths = patch.multiple(stage, ROOT=self.base, CACHE=self.cache, ARTIFACTS=self.products,
                               SOURCE=self.source, DESTINATION=self.trial)
        paths.start()
        self.addCleanup(paths.stop)
        validate = patch.object(stage, "check_bundle")
        self.validate = validate.start()
        self.addCleanup(validate.stop)
        active = patch.object(stage, "in_use", return_value=False)
        self.active = active.start()
        self.addCleanup(active.stop)
        messages = patch.object(stage, "print", create=True)
        messages.start()
        self.addCleanup(messages.stop)

    def test_refuses_unowned_or_active_copy(self):
        self.marker.unlink()
        with self.assertRaises(ValueError):
            stage.stage()
        self.marker.write_bytes(b"unexpected\n")
        with self.assertRaises(ValueError):
            stage.stage()
        self.marker.write_bytes(stage.MARKER)
        self.active.return_value = True
        with self.assertRaises(ValueError):
            stage.stage()
        self.assertEqual((self.trial / "fixture").read_text(), "old")

    def test_registered_idle_service_blocks_replacement(self):
        binary = self.trial / "Contents/MacOS/栏间网络统计"
        binary.parent.mkdir(parents=True)
        binary.touch()
        with patch.object(stage, "background_registered", return_value=True):
            with self.assertRaises(ValueError):
                stage.stage()
        self.assertEqual((self.trial / "fixture").read_text(), "old")

    def test_previous_agent_cannot_be_overwritten_while_registered(self):
        binary = self.trial / "Contents/MacOS/BarSpaceUsage"
        binary.parent.mkdir(parents=True)
        binary.touch()
        with patch.object(stage, "background_registered", return_value=True):
            with self.assertRaises(ValueError):
                stage.stage()
        self.validate.assert_any_call(self.trial, previous=True)
        self.assertEqual((self.trial / "fixture").read_text(), "old")

    def test_marker_is_never_followed(self):
        other = self.base / "other"
        other.write_bytes(stage.MARKER)
        self.marker.unlink()
        self.marker.symlink_to(other)
        with self.assertRaises(ValueError):
            stage.stage()
        self.assertTrue(self.marker.is_symlink())
        self.assertEqual(other.read_bytes(), stage.MARKER)
        self.assertEqual((self.trial / "fixture").read_text(), "old")

    def test_starting_during_copy_aborts(self):
        self.active.side_effect = [False, True]
        with self.assertRaises(ValueError):
            stage.stage()
        self.assertEqual((self.trial / "fixture").read_text(), "old")

    def test_rollback_preserves_original(self):
        def simulate_signature_rejection(path, **kwargs):
            if path == self.trial and (path / "fixture").read_text() == "new":
                raise ValueError("rejected")
        self.validate.side_effect = simulate_signature_rejection
        with self.assertRaisesRegex(ValueError, "rejected"):
            stage.stage()
        self.assertEqual((self.trial / "fixture").read_text(), "old")
        self.assertEqual(sorted(x.name for x in self.products.iterdir()), [".barspace-local", "BarSpace.app"])

    def test_success_with_and_without_prior_copy(self):
        stage.stage()
        self.assertEqual((self.trial / "fixture").read_text(), "new")
        self.marker.unlink()
        self.trial.rename(self.base / "old-app")
        stage.stage()
        self.assertEqual(self.marker.read_bytes(), stage.MARKER)
        self.assertEqual((self.trial / "fixture").read_text(), "new")

    def test_retirement_is_restricted_to_verified_cache(self):
        other = self.base / "Elsewhere/BarSpace.app"
        other.mkdir(parents=True)
        debug = self.cache / "Debug/BarSpace.app"
        debug.parent.mkdir()
        debug.symlink_to(other, target_is_directory=True)
        def record(p):
            return "+    app.barspace.mac.share(1)   " + str(p / "Contents/PlugIns/BarSpaceShare.appex")
        full = [record(debug), record(self.source), record(self.trial), record(other)]
        self.assertTrue(stage.registered(self.source, full))
        self.assertFalse(stage.registered(self.source, ["prefix" + record(self.source).split("   ")[-1]]))
        with patch.object(stage, "REGISTER", Path("/usr/bin/true")), \
                patch.object(stage, "registered_copies", side_effect=[full, [record(self.trial)]]), \
                patch.object(stage.subprocess, "run") as commands:
            stage.retire_build_copies()
            commands.assert_called_once_with(["/usr/bin/true", "-u", str(self.source)],
                                              check=True, capture_output=True)
        self.validate.assert_called_once_with(self.source)
        self.assertTrue(debug.is_symlink())


if __name__ == "__main__":
    unittest.main()
