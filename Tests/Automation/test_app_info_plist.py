"""Validate the app's Info.plist text without invoking the build script."""

from pathlib import Path
import plistlib
import re
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
SCRIPT = ROOT / "scripts/build-app.sh"
SPECIFICATION = ROOT / "docs/specs/credential-sync.md"
RESOURCES = ROOT / "Sources/AskKeyAppKit/Resources"


class AppInfoPlistTests(unittest.TestCase):
    def properties(self):
        """What the script writes in every mode, before a mode adds its own keys."""
        source = SCRIPT.read_text(encoding="utf-8")
        matches = re.findall(
            r'^cat > "\$APP/Contents/Info\.plist" <<PLIST\n(.*?)^PLIST$',
            source, re.MULTILINE | re.DOTALL
        )
        self.assertEqual(len(matches), 1, "Expected one app Info.plist heredoc")
        # Unexpanded bundle ID and version variables are valid plist strings.
        contents = matches[0].encode("utf-8")
        with tempfile.TemporaryDirectory() as temporary:
            plist = Path(temporary) / "Info.plist"
            plist.write_bytes(contents)
            result = subprocess.run(
                ["plutil", "-lint", str(plist)],
                text=True, capture_output=True
            )
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        return plistlib.loads(contents)

    def localized(self, language):
        result = subprocess.run(
            ["plutil", "-convert", "xml1", "-o", "-", str(RESOURCES / f"{language}.lproj/InfoPlist.strings")],
            capture_output=True, check=True
        )
        return plistlib.loads(result.stdout)

    def test_generated_plist_enables_localized_display_names(self):
        properties = self.properties()
        self.assertEqual(properties["CFBundleName"], "Ask Key")
        self.assertEqual(properties["CFBundleDisplayName"], "Ask Key")
        self.assertIs(properties["LSHasLocalizedDisplayName"], True)
        self.assertEqual(properties["CFBundleDevelopmentRegion"], "en")

    def test_the_camera_sentences_are_those_of_the_copy_table(self):
        # Without this key macOS ends an App that asks for the camera (#512).
        rows = re.findall(r"^\| camera use \(Info\.plist\) \| (.+?) \| (.+?) \|$",
                          SPECIFICATION.read_text(encoding="utf-8"), re.MULTILINE)
        self.assertEqual(len(rows), 1, "Expected one row for the camera's sentence")
        english, chinese = rows[0]
        self.assertEqual(self.properties()["NSCameraUsageDescription"], english)
        self.assertNotIn("NSCameraUsageDescription", self.localized("en"))
        self.assertEqual(self.localized("zh-Hans")["NSCameraUsageDescription"], chinese)


if __name__ == "__main__":
    unittest.main()
