"""Offline tests. All mutable source and product fixtures live in a temporary tree."""
from pathlib import Path
import plistlib
import shutil
import struct
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Scripts"))
import build_number as numbers

START = """// release
MARKETING_VERSION = 0.1.4
CURRENT_PROJECT_VERSION = 6 // shared
BARSPACE_BUILD_TRACK = daily
BARSPACE_BUILD_ITERATION = 2
OTHER = unchanged
"""
FIRST = numbers.Build("0.1.4", "6", "daily", "2")


class NumberTests(unittest.TestCase):
    def setUp(self):
        box = tempfile.TemporaryDirectory()
        self.addCleanup(box.cleanup)
        self.root = Path(box.name)
        self.config = self.root / "Config/Project.xcconfig"
        self.config.parent.mkdir()
        self.config.write_bytes(START.replace("\n", "\r\n").encode())

    def test_two_tracks_share_a_counter(self):
        self.assertEqual(numbers.read_config(self.config), FIRST)
        for track, expected in [
                ("daily", ("0.1.4", "7", "daily", "3")),
                ("daily", ("0.1.4", "8", "daily", "4")),
                ("stable", ("0.1.5", "9", "stable", "1")),
                ("daily", ("0.1.5", "10", "daily", "2"))]:
            self.assertEqual(numbers.advance(self.config, track=track), expected)
            self.assertEqual(numbers.read_config(self.config), expected)
        self.assertIn(b"10 // shared\r\n", self.config.read_bytes())
        self.assertTrue(self.config.read_bytes().endswith(b"OTHER = unchanged\r\n"))
        self.assertEqual(numbers.advance(self.config, track="stable", version="0.1.6", expect="10"),
                         ("0.1.6", "11", "stable", "1"))

    def test_first_daily_and_earliest_next_stable(self):
        legacy = numbers.Build("0.1.4", "5", "stable", "1")
        self.assertEqual(numbers.successor(legacy, "daily"), FIRST)
        with self.assertRaises(ValueError):
            numbers.successor(legacy, "stable")
        self.assertEqual(numbers.advance(self.config, track="stable", expect="6"),
                         ("0.1.5", "7", "stable", "1"))
        for invalid in [numbers.Build("0.1.5", "6", "stable", "1"),
                        numbers.Build("0.1.5", "7", "daily", "2"),
                        numbers.Build("0.1.6", "7", "stable", "1"),
                        numbers.Build("0.1.4", "7", "daily", "2")]:
            with self.subTest(invalid=invalid), self.assertRaises(ValueError):
                invalid.checked()

    def test_rejected_transitions_are_atomic(self):
        original = self.config.read_bytes()
        for options in [dict(track="stable", version="0.1.10"), dict(track="daily", version="0.1.5"), dict(track="stable", version="0.1.4"),
                        dict(version="0.1.3"), dict(expect="5"), dict(track="other"), dict(version="")]:
            with self.subTest(options=options), self.assertRaises(ValueError):
                numbers.advance(self.config, **options)
            self.assertEqual(self.config.read_bytes(), original)
        with patch.object(numbers.os, "replace", side_effect=OSError), self.assertRaises(OSError):
            numbers.advance(self.config)
        self.assertEqual(self.config.read_bytes(), original)
        self.assertEqual(list(self.config.parent.iterdir()), [self.config])

    def test_invalid_or_ambiguous_source(self):
        for key in numbers.KEYS:
            for suffix in [" = 1", "[sdk=macosx*] = 1", " += 1"]:
                with self.assertRaises(ValueError):
                    numbers.parse(START + key + suffix)
            with self.assertRaises(ValueError):
                numbers.parse(START.replace(key, "REMOVED"))
        for bad in ["0", "-2", "01", "1.2", "６", "$(OTHER)", "2147483648", ""]:
            for key in ("CURRENT_PROJECT_VERSION", "BARSPACE_BUILD_ITERATION"):
                with self.assertRaises(ValueError):
                    numbers.parse(START.replace(key + " = ", key + " = " + bad + " // "))
        for value in ("0.1", "0.01.5", "0.1.4-beta", "0.1.3", "0.1.5"):
            with self.assertRaises(ValueError):
                numbers.parse(START.replace("0.1.4", value))
        for invalid in [FIRST._replace(track="stable"), FIRST._replace(number="5"),
                        FIRST._replace(iteration="1"), FIRST._replace(number="7")]:
            with self.assertRaises(ValueError):
                invalid.checked()

    def test_counter_exhaustion_and_stale_input(self):
        last = numbers.Build("0.1.5", str(numbers.MAX_BUILD), "stable", "1").checked()
        for track in numbers.TRACKS:
            with self.assertRaises(ValueError):
                numbers.successor(last, track)
        numbers.advance(self.config, track="daily")
        with patch.object(numbers, "CONFIG", self.config), patch.object(
                sys, "argv", ["build_number.py", "verify", "unused.app", *FIRST]):
            with self.assertRaisesRegex(ValueError, "changed during"):
                numbers.main()

    def test_processes_never_allocate_the_same_number(self):
        script = self.root / "Scripts/build_number.py"
        script.parent.mkdir()
        shutil.copyfile(numbers.__file__, script)
        args = [sys.executable, "-B", str(script), "next", "--track", "daily"]
        processes = [subprocess.Popen(args, stdout=subprocess.PIPE, text=True) for _ in range(6)]
        results = [p.communicate(timeout=15)[0].split() for p in processes]
        self.assertTrue(all(p.returncode == 0 for p in processes))
        self.assertEqual(sorted(results, key=lambda r: int(r[1])),
                         [["0.1.4", str(i), "daily", str(i - 4)] for i in range(7, 13)])
        self.assertEqual(numbers.read_config(self.config), ("0.1.4", "12", "daily", "8"))


def thin(cpu, info):
    raw = plistlib.dumps(info, fmt=plistlib.FMT_BINARY if cpu == 0x1000007 else plistlib.FMT_XML)
    header = struct.pack("<8I", 0xfeedfacf, cpu, 0, 2, 1, 152, 0, 0)
    segment = struct.pack("<II16s4Q4I", 0x19, 152, b"__TEXT", 0, 0, 0, 0, 0, 0, 1, 0)
    section = struct.pack("<16s16sQQI28x", b"__info_plist", b"__TEXT", 0, len(raw), 184)
    return header + segment + section + raw


def universal(info, second):
    arm, intel = 0x100000c, 0x1000007
    a, b = thin(arm, info), thin(intel, second)
    return (struct.pack(">II", 0xcafebabe, 2) + struct.pack(">5I", arm, 0, 48, len(a), 0) +
            struct.pack(">5I", intel, 0, 48 + len(a), len(b), 0) + a + b)


class ProductTests(unittest.TestCase):
    def test_each_component_and_each_slice(self):
        with tempfile.TemporaryDirectory() as root:
            app = Path(root) / "BarSpace.app"
            files = {"": "Info.plist", ".share": "PlugIns/BarSpaceShare.appex/Contents/Info.plist",
                     ".usage": "MacOS/栏间网络统计", ".pluginrunner": "MacOS/BarSpacePluginRunner"}

            def write(suffix, **changes):
                path = app / "Contents" / files[suffix]
                path.parent.mkdir(parents=True, exist_ok=True)
                info = dict(CFBundleIdentifier="app.barspace.mac" + suffix,
                            CFBundleShortVersionString="0.1.4", CFBundleVersion="6")
                if not suffix:
                    info.update(BarSpaceBuildTrack="daily", BarSpaceBuildIteration="2")
                modified = dict(info, **changes)
                path.write_bytes(plistlib.dumps(modified) if path.suffix == ".plist"
                                 else universal(info, modified))

            for suffix in files:
                write(suffix)
            numbers.verify_product(app, FIRST)
            for suffix in files:
                for change in [dict(CFBundleVersion="5"), dict(CFBundleShortVersionString="0.1.5"),
                               dict(CFBundleIdentifier="wrong")]:
                    write(suffix, **change)
                    with self.subTest(suffix=suffix, change=change), self.assertRaises(ValueError):
                        numbers.verify_product(app, FIRST)
                write(suffix)
            for change in [dict(BarSpaceBuildTrack="stable"), dict(BarSpaceBuildIteration="1"),
                           dict(BarSpaceBuildIteration=2)]:
                write("", **change)
                with self.assertRaises(ValueError):
                    numbers.verify_product(app, FIRST)


if __name__ == "__main__":
    unittest.main()
