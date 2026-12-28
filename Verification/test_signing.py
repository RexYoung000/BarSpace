"""Team selection with synthetic certificates, without reading the keychain."""
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Scripts"))
import local_identity as signing


class SigningTests(unittest.TestCase):
    def setUp(self):
        box = tempfile.TemporaryDirectory()
        self.addCleanup(box.cleanup)
        self.config = Path(box.name) / "Local.xcconfig"

    def test_local_team_prevents_shell_override(self):
        self.config.write_text("DEVELOPMENT_TEAM = AAAAAAAAAA // local\n")
        for hint in (None, "AAAAAAAAAA"):
            self.assertEqual(signing.configured_team(self.config, hint), "AAAAAAAAAA")
        with self.assertRaisesRegex(ValueError, "不一致"):
            signing.configured_team(self.config, "BBBBBBBBBB")

    def test_missing_config_allows_explicit_team(self):
        self.assertIsNone(signing.configured_team(self.config, None))
        self.assertEqual(signing.configured_team(self.config, "BBBBBBBBBB"), "BBBBBBBBBB")
        with self.assertRaises(ValueError):
            signing.configured_team(self.config, "")

    def test_invalid_or_duplicate_local_team_never_falls_back(self):
        for value in ("", "DEVELOPMENT_TEAM = bad", "DEVELOPMENT_TEAM = $(OTHER_TEAM)",
                      "DEVELOPMENT_TEAM=AAAAAAAAAA\nDEVELOPMENT_TEAM=BBBBBBBBBB"):
            with self.subTest(value=value), self.assertRaises(ValueError):
                self.config.write_text(value)
                signing.configured_team(self.config, "AAAAAAAAAA")

    @patch.object(signing, "output")
    def test_longest_valid_identity_only_within_selected_team(self, output):
        def identities(*args, **kwargs):
            if "find-identity" in args:
                return "".join(c * 40 + ' "Apple Development: Test"\n' for c in "ABC")
            if "find-certificate" in args:
                return "".join(f"-----BEGIN CERTIFICATE-----{c}-----END CERTIFICATE-----" for c in "ABCD")
            c = kwargs["input"].split("-----")[2]
            team = "B" if c == "B" else "A"
            year = {"A": 2027, "B": 2030, "C": 2028, "D": 2031}[c]
            return f"OU={team * 10}\nnotAfter=Jan  2 10:00:00 {year} GMT\nFingerprint={c * 40}"

        output.side_effect = identities
        self.assertEqual(signing.find_identity("AAAAAAAAAA"), ("AAAAAAAAAA", "C" * 40))
        with self.assertRaisesRegex(ValueError, "多个开发团队"):
            signing.find_identity(None)
        with self.assertRaisesRegex(ValueError, "未找到"):
            signing.find_identity("CCCCCCCCCC")


if __name__ == "__main__":
    unittest.main()
