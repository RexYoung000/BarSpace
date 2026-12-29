"""Local packaging guard tests. No mounts, signing identity or external tools."""
from pathlib import Path
import runpy
import sys
import tempfile
import unittest
from unittest.mock import patch

module = runpy.run_path(str(Path(__file__).resolve().parents[1] / "Scripts/package-dmg"))


class DMGChecks(unittest.TestCase):
    def test_hidden_payloads_are_rejected(self):
        with tempfile.TemporaryDirectory() as work:
            root = Path(work)
            for name in ("栏间.app", ".background", ".fseventsd"):
                (root / name).mkdir()
            for name in ("Applications", ".background/Kitty.tiff", ".DS_Store", ".fseventsd/fseventsd-uuid"):
                (root / name).touch()
            check = module["check_entries"]
            check(root)
            for name in (".extra", ".background/extra", ".fseventsd/extra"):
                with self.subTest(name=name):
                    (root / name).touch()
                    with self.assertRaises(ValueError):
                        check(root)
                    (root / name).unlink()
            for name in (".DS_Store", ".background/Kitty.tiff"):
                path = root / name
                path.unlink()
                path.mkdir()
                with self.assertRaisesRegex(ValueError, "regular"):
                    check(root)
                path.rmdir()
                path.touch()

    def test_swapping_verified_image_is_rejected(self):
        with tempfile.TemporaryDirectory() as work:
            original = Path(work) / "fixture.dmg"
            original.write_bytes(b"first")
            def swap(folder, image, *_):
                self.assertNotEqual(original, image)
                self.assertEqual(image.read_bytes(), b"first")
                original.write_bytes(b"second")

            main = module["main"]
            with patch.object(sys, "argv", ["package-dmg", "--verify", "x.app", "x.tiff", str(original)]), \
                 patch.dict(main.__globals__, check_app=lambda _: "test", check_background=lambda _: None,
                            verify=swap), self.assertRaisesRegex(ValueError, "Source differs"):
                main()


if __name__ == "__main__":
    unittest.main()
