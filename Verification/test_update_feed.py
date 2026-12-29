"""Offline policy and CLI tests. Substitute all Sparkle and DMG operations, never touch Keychain."""
import base64
from contextlib import redirect_stdout
from importlib.machinery import SourceFileLoader
from importlib.util import module_from_spec, spec_from_loader
import io
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch
import xml.etree.ElementTree as ET

scripts = Path(__file__).resolve().parents[1] / "Scripts"
sys.path.insert(0, str(scripts))
loader = SourceFileLoader("prepare_update", str(scripts / "prepare-update"))
feed = module_from_spec(spec_from_loader(loader.name, loader))
loader.exec_module(feed)
NS = feed.NS
Release = feed.Release
LOCAL = "http://127.0.0.1:8123/"
BUNDLE = "app.barspace.rehearsal.test"
LATEST = "https://github.com/ssdiwu/BarSpace/releases/latest/download/appcast.xml"
DAILY = "https://raw.githubusercontent.com/ssdiwu/BarSpace/daily/updates/appcast.xml"


class FeedTests(unittest.TestCase):
    def setUp(self):
        network = patch.object(subprocess, "check_output", side_effect=AssertionError("Unexpected external command"))
        self.external = network.start()
        self.addCleanup(network.stop)
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        (self.root / ".build").mkdir()
        (self.root / "generate_appcast").touch()
        self.key = self.root / "dummy"
        self.key.touch()
        self.notes = self.root / "notes"
        self.notes.write_text("A & B")
        self.verified_inputs = set()
        self.events = []
        self.fail_final = False
        self.info = dict(CFBundleIdentifier=BUNDLE, SUFeedURL=LOCAL+"appcast.xml",
                         BarSpaceUpdateChannel="rehearsal", SUPublicEDKey=base64.b64encode(bytes(32)).decode(),
                         SUVerifyUpdateBeforeExtraction=True, SURequireSignedFeed=True,
                         SUSignedFeedFailureExpirationInterval=0,
                         SURequireFeedBundleIdentifier=True, SUAutomaticallyUpdate=False,
                         SUAllowsAutomaticUpdates=False, SUAllowsKeyRotationBeforeExtraction=False,
                         SUAllowsPackageUpdates=False)

    def tool(self, binary, *args):
        if self.info["BarSpaceUpdateChannel"] == "github":
            if binary in ("codesign", "xcrun"):
                return
            self.assertEqual(args[:2], ("--account", "app.barspace.mac.sparkle"))
            if binary.name == "generate_keys":
                return self.info["SUPublicEDKey"]
        else:
            self.assertEqual(args[:2], ("--ed-key-file", self.key.resolve()))
        if binary.name == "generate_appcast":
            daily = self.info["BarSpaceBuildTrack"] == "daily"
            self.assertEqual("--channel" in args, daily)
            if daily:
                self.assertEqual(args[args.index("--channel")+1], "daily")
            prefix = args[args.index("--download-url-prefix")+1]
            if self.info["BarSpaceUpdateChannel"] == "rehearsal":
                self.assertEqual(prefix, LOCAL)
            folder = args[-1]
            image, = folder.glob("*.dmg")
            self.assertFalse(list(folder.glob("*.xml")))
            track = "<sparkle:channel>daily</sparkle:channel>" if daily else ""
            xml = f"""<rss xmlns:sparkle="{NS[1:-1]}"><channel>
            <sparkle:bundleIdentifier>{self.info['CFBundleIdentifier']}</sparkle:bundleIdentifier><item><title>Version</title>{track}
            <sparkle:version>{self.info['CFBundleVersion']}</sparkle:version>
            <sparkle:shortVersionString>{self.info['CFBundleShortVersionString']}</sparkle:shortVersionString>
            <description><![CDATA[<p>A &amp; B</p>]]></description>
            <enclosure url="{prefix}{image.name}" length="3" sparkle:edSignature="fixture"/>
            </item></channel></rss><!-- generated -->""".encode()
            (folder / "appcast.xml").write_bytes(xml)
            self.verified_inputs.add(xml)
            self.events.append("generate")
            return
        self.assertEqual(binary.name, "sign_update")
        if args[2] == "--verify" and len(args) == 5:
            self.assertEqual(args[3].read_bytes(), b"dmg")
            self.assertEqual(args[4], "fixture")
            self.events.append("verify-dmg")
            return
        path = args[-1]
        data = path.read_bytes()
        if args[2] == "--verify":
            self.events.append("verify-" + path.name)
            if data not in self.verified_inputs or (self.fail_final and data.endswith(b"<!-- final -->")):
                raise subprocess.CalledProcessError(1, "mock verify")
        else:
            self.assertEqual(len(args), 3)
            self.assertNotIn(b"<!-- generated -->", data)
            self.assertIn(b"xmlns:sparkle=", data)
            self.events.append("sign")
            signed = data + b"<!-- final -->"
            path.write_bytes(signed)
            self.verified_inputs.add(signed)

    def generate(self, version, build, iteration, previous=None, rehearsal=True, filename=None):
        self.events.clear()
        track = "stable" if iteration == 1 else "daily"
        self.info.update(CFBundleShortVersionString=version, CFBundleVersion=str(build),
                         BarSpaceBuildTrack=track, BarSpaceBuildIteration=str(iteration))
        self.folder = Path(tempfile.mkdtemp(dir=self.root))
        suffix = "" if track == "stable" else f"-daily.{build}"
        image = self.folder / (filename or f"BarSpace-{version}{suffix}.dmg")
        image.write_bytes(b"dmg")
        argv = ["prepare-update", str(image), str(self.notes)]
        if rehearsal:
            argv.extend(["--rehearsal-key", str(self.key)])
        if previous:
            argv.extend(["--previous", str(previous)])
        output = io.StringIO()
        with patch.multiple(feed, ROOT=self.root, TOOLS=self.root, run=self.tool,
                            inspect_image=lambda *_: self.info), patch.object(sys, "argv", argv), redirect_stdout(output):
            feed.main()
        self.output = output.getvalue()
        return self.folder / "appcast.xml"

    def test_chain_and_rollover(self):
        stable = self.generate("0.1.5", 6, 1)
        first = self.generate("0.1.5", 7, 2, stable)
        second = self.generate("0.1.5", 8, 3, first)
        self.assertEqual(self.events, ["verify-previous.xml", "generate", "verify-appcast.xml",
                                       "verify-dmg", "sign", "verify-appcast.xml"])
        items = ET.parse(second).findall("channel/item")
        self.assertEqual([i.findtext(NS+"shortVersionString") for i in items],
                         ["0.1.5 (3) Daily", "0.1.5 (2) Daily", "0.1.5 (1)"])
        self.assertEqual([i.findtext(NS+"channel") for i in items], ["daily", "daily", None])
        self.assertEqual([i.findtext(NS+"version") for i in items], ["8", "7", "6"])
        self.assertEqual(items[0].find("enclosure").get("url"), LOCAL+"BarSpace-0.1.5-daily.8.dmg")
        self.assertEqual(items[-1].findtext("description"), "<p>A &amp; B</p>")
        for args in [("0.1.6", 8, 1), ("0.1.5", 7, 4), ("0.1.5", 9, 3),
                     ("0.1.5", 9, 5), ("0.1.6", 9, 4), ("0.1.7", 9, 1),
                     ("0.1.6", 10, 1), ("0.1.5", 10, 4)]:
            with self.subTest(args=args), self.assertRaises(SystemExit):
                self.generate(*args, previous=second)
        result = self.generate("0.1.6", 9, 1, second)
        items = ET.parse(result).findall("channel/item")
        self.assertEqual([i.findtext("title") for i in items], ["0.1.6 (1)"])
        self.assertIsNone(items[0].find(NS+"channel"))
        self.assertEqual(items[0].findtext(NS+"version"), "9")
        self.external.assert_not_called()

    def test_rejects_legacy_version_override(self):
        for key in ("version", "shortVersionString"):
            previous = self.generate("0.1.5", 6, 1)
            data = previous.read_bytes().replace(b"<enclosure ", f'<enclosure sparkle:{key}="999" '.encode())
            previous.write_bytes(data)
            self.verified_inputs.add(data)
            with self.assertRaisesRegex(SystemExit, "Ambiguous enclosure"):
                self.generate("0.1.5", 7, 2, previous)

    def test_rehearsal_preserves_existing_trees_and_refuses_links(self):
        loader = SourceFileLoader("lab", str(scripts / "check-updates"))
        lab = module_from_spec(spec_from_loader(loader.name, loader))
        loader.exec_module(lab)
        folder = self.root.resolve() / "build/update-lab-12345678"
        folder.mkdir(parents=True)
        sentinel = self.root / "keep"
        sentinel.write_text("original")
        with patch.object(lab, "ROOT", self.root.resolve()):
            for name in ["data", "lab.key", "7"]:
                link = folder / name
                link.symlink_to(sentinel)
                with self.assertRaisesRegex(SystemExit, "Unexpected link"):
                    lab.settings(folder)
                link.unlink()
            (folder / "source").symlink_to(self.root)
            with self.assertRaisesRegex(SystemExit, "fresh rehearsal"):
                lab.prepare(folder, {})
            self.assertEqual(sentinel.read_text(), "original")

    def github_legacy(self):
        old = self.generate("0.1.4", 5, 1)
        raw = old.read_bytes().replace(b"0.1.4 (1)", b"0.1.4").replace(BUNDLE.encode(), b"app.barspace.mac")
        raw = raw.replace(LOCAL.encode(), b"https://github.com/ssdiwu/BarSpace/releases/download/v0.1.4/")
        old.write_bytes(raw)
        self.verified_inputs.add(raw)
        self.info.update(CFBundleIdentifier="app.barspace.mac", SUFeedURL=LATEST, BarSpaceUpdateChannel="github")
        self.external.side_effect = None
        self.external.return_value = raw + b"200"
        return old

    def test_migration(self):
        old = self.github_legacy()
        raw = old.read_bytes()
        original = ET.fromstring(raw).find("channel/item")
        for args in [("0.1.5", 6, 1), ("0.1.4", 6, 3), ("0.1.6", 6, 1),
                     ("0.1.5", 5, 1), ("0.1.5", 7, 1), ("0.1.4", 7, 3)]:
            with self.subTest(args=args), self.assertRaises(SystemExit):
                self.generate(*args, previous=old, rehearsal=False)
            self.assertFalse((self.folder / "appcast.xml").exists())
        first = self.generate("0.1.4", 6, 2, old, rehearsal=False)
        self.assertIn("0.1.4 (2) Daily · build 6", self.output)
        self.assertEqual(self.external.call_args.args[0][-1], LATEST)
        self.assertEqual(self.events, ["verify-previous.xml", "generate", "verify-appcast.xml",
                                       "verify-dmg", "sign", "verify-appcast.xml"])
        self.assertEqual(old.read_bytes(), raw)
        daily, baseline = ET.parse(first).findall("channel/item")
        self.assertEqual(daily.findtext(NS+"version"), "6")
        self.assertEqual(daily.findtext(NS+"shortVersionString"), "0.1.4 (2) Daily")
        self.assertEqual(daily.findtext(NS+"channel"), "daily")
        self.assertEqual(daily.find("enclosure").get("url"),
                         "https://github.com/ssdiwu/BarSpace/releases/download/v0.1.4-daily.6/BarSpace-0.1.4-daily.6.dmg")
        self.assertEqual(baseline.findtext(NS+"shortVersionString"), "0.1.4 (1)")
        self.assertIsNone(baseline.find(NS+"channel"))
        self.assertEqual(baseline.findtext(NS+"version"), "5")
        self.assertEqual(baseline.find("enclosure").attrib, original.find("enclosure").attrib)
        self.assertEqual(baseline.findtext("description"), original.findtext("description"))
        self.assertEqual(baseline.findtext("title"), original.findtext("title"))
        for version, build, iteration, expected in [("0.1.4", 7, 3, ["7", "6", "5"]),
                                                    ("0.1.5", 8, 1, ["8"]),
                                                    ("0.1.5", 9, 2, ["9", "8"])]:
            self.external.return_value = first.read_bytes() + b"200"
            first = self.generate(version, build, iteration, first, rehearsal=False)
            self.assertEqual(self.external.call_args.args[0][-1], DAILY)
            self.assertEqual([i.findtext(NS+"version") for i in ET.parse(first).findall("channel/item")], expected)

    def test_first_daily_requires_original_legacy(self):
        old = self.github_legacy()
        raw = old.read_bytes()
        self.external.return_value = raw + b"\n200"
        with self.assertRaisesRegex(SystemExit, "Latest"):
            self.generate("0.1.4", 6, 2, old, rehearsal=False)
        self.assertEqual(self.events, ["verify-previous.xml"])
        normalized = raw.replace(b">0.1.4</sparkle:", b">0.1.4 (1)</sparkle:")
        self.assertNotEqual(raw, normalized)
        self.verified_inputs.add(normalized)
        old.write_bytes(normalized)
        self.external.return_value = normalized + b"200"
        with self.assertRaises(SystemExit):
            self.generate("0.1.4", 6, 2, old, rehearsal=False)
        self.assertEqual(self.events, ["verify-previous.xml"])

    def test_production_rollover_requires_real_daily_history(self):
        old = self.github_legacy()
        # A signed but renumbered stable 0.1.4 at 6 would appear to be a
        # consecutive predecessor of 0.1.5 at 7, bypassing the first daily.
        shifted = old.read_bytes().replace(b">0.1.4</sparkle:", b">0.1.4 (1)</sparkle:").replace(b">5<", b">6<")
        old.write_bytes(shifted)
        self.verified_inputs.add(shifted)
        self.external.return_value = shifted + b"200"
        with self.assertRaisesRegex(SystemExit, "Inconsistent sequence"):
            self.generate("0.1.5", 7, 1, old, rehearsal=False)
        self.assertEqual(self.external.call_args.args[0][-1], DAILY)
        self.assertEqual(self.events, ["verify-previous.xml"])

    def test_signed_but_stale_previous(self):
        old = self.github_legacy()
        base = self.generate("0.1.4", 6, 2, old, rehearsal=False)
        raw = base.read_bytes()

        def check():
            return self.generate("0.1.4", 7, 3, base, rehearsal=False)

        self.external.return_value = raw + b"200"
        newer = check().read_bytes()
        command = self.external.call_args.args[0]
        self.assertEqual(command[-1], DAILY)
        self.assertEqual(command[command.index("--proto-redir")+1], "=https")
        self.assertLessEqual(self.external.call_args.kwargs["timeout"], 12)
        for published in (newer, old.read_bytes(), raw + b"\n"):
            self.external.return_value = published + b"200"
            with self.assertRaisesRegex(SystemExit, "--previous"):
                check()
            self.assertEqual(self.events, ["verify-previous.xml"])
        self.external.reset_mock()
        self.external.return_value = raw + b"200"
        self.verified_inputs.remove(raw)
        with self.assertRaises(subprocess.CalledProcessError):
            check()
        self.external.assert_not_called()
        self.verified_inputs.add(raw)
        self.external.return_value = raw + b"503"
        with self.assertRaises(SystemExit):
            check()
        for failure in [subprocess.TimeoutExpired("curl", 10), subprocess.CalledProcessError(1, "curl")]:
            self.external.side_effect = failure
            with self.assertRaises(SystemExit):
                check()
        self.assertTrue(all(call.args[0][-1] == DAILY for call in self.external.call_args_list))

    def test_signed_history_cannot_skip_a_global_build(self):
        stable = self.generate("0.1.5", 6, 1)
        daily = self.generate("0.1.5", 7, 2, stable)
        gap = daily.read_bytes().replace(b">7<", b">8<").replace(b"daily.7.dmg", b"daily.8.dmg")
        self.assertNotEqual(gap, daily.read_bytes())
        daily.write_bytes(gap)
        self.verified_inputs.add(gap)
        with self.assertRaisesRegex(SystemExit, "Global build"):
            self.generate("0.1.6", 9, 1, daily)
        self.assertEqual(self.events, ["verify-previous.xml"])

    def test_signed_feed_failure_must_not_expire(self):
        field = "SUSignedFeedFailureExpirationInterval"
        self.info.pop(field)
        with self.assertRaisesRegex(SystemExit, field):
            self.generate("0.1.5", 6, 1)
        for value in (False, "0", 1, -1):
            self.info[field] = value
            with self.subTest(value=value), self.assertRaisesRegex(SystemExit, field):
                self.generate("0.1.5", 6, 1)
        self.info[field] = 0.0
        self.generate("0.1.5", 6, 1)

    def test_bad_input_and_signature(self):
        with self.assertRaises(SystemExit):
            self.generate("0.1.5", 6, 1, rehearsal=False)
        with self.assertRaises(SystemExit):
            self.generate("0.1.5", 7, 2)
        base = self.generate("0.1.5", 6, 1)
        with self.assertRaises(SystemExit):
            self.generate("0.1.5", 7, 2, base, filename="BarSpace-0.1.5-daily.2.dmg")
        self.fail_final = True
        with self.assertRaises(subprocess.CalledProcessError):
            self.generate("0.1.5", 7, 2, base)
        self.assertFalse((self.folder / "appcast.xml").exists())
        self.fail_final = False
        base.write_bytes(b"unverified")
        with self.assertRaises(subprocess.CalledProcessError):
            self.generate("0.1.5", 7, 2, base)
        self.assertEqual(self.events, ["verify-previous.xml"])

    def test_invalid_signed_history(self):
        base = self.generate("0.1.5", 6, 1)
        path = self.generate("0.1.5", 7, 2, base)
        original = path.read_bytes()
        for before, after in [(BUNDLE, "wrong"), (LOCAL, "http://127.0.0.1:9999/"),
                              ("(2) Daily", "(3) Daily"), (">daily<", ">beta<"), (">7<", ">6<")]:
            with self.subTest(before=before):
                data = original.replace(before.encode(), after.encode())
                self.assertNotEqual(data, original)
                path.write_bytes(data)
                self.verified_inputs.add(data)
                with self.assertRaises(SystemExit):
                    self.generate("0.1.6", 8, 1, path)
        root = ET.fromstring(original)
        channel = root.find("channel")
        channel.remove(channel.findall("item")[-1])
        ET.ElementTree(root).write(path)
        self.verified_inputs.add(path.read_bytes())
        with self.assertRaises(SystemExit):
            self.generate("0.1.6", 8, 1, path)

    def test_identity(self):
        for track, iteration in [("daily", "1"), ("stable", "2"), ("stable", 1),
                                 ("daily", "02"), ("beta", "2"), ("stable", None)]:
            with self.assertRaises(SystemExit):
                Release("0.1.5", "6", track, iteration)
        label = Release("0.1.5", "12", "daily", "3").label
        self.assertEqual(feed.asset_prefix(label, None),
                         "https://github.com/ssdiwu/BarSpace/releases/download/v0.1.5-daily.12/")


if __name__ == "__main__":
    unittest.main()
