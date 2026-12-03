"""Check that notarized packaging accepts only the updater keys build-app.sh writes for Release."""

import base64
import functools
import importlib.util
import json
from pathlib import Path
import plistlib
import shutil
import subprocess
import unittest

ROOT = Path(__file__).resolve().parents[2]
PLIST_ERROR = "Error: App Info.plist"
SOURCE_ERROR = "from scripts/build-app.sh"


@functools.lru_cache(maxsize=None)
def automation_module(name):
    spec = importlib.util.spec_from_file_location(f"{name}_updater_keys", ROOT / f"Tests/Automation/{name}.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def release_updater_keys():
    """The Info.plist values that build-app.sh writes in Release mode, from the keys its test pins."""
    sparkle = automation_module("test_build_app_sparkle")
    public_key = "".join((ROOT / "scripts/sparkle-public-key.txt").read_text(encoding="ascii").split())
    variables = {"$SPARKLE_FEED_URL": sparkle.FEED_URL, "$SPARKLE_PUBLIC_KEY": public_key}
    parse = {"string": str, "bool": {"true": True, "false": False}.__getitem__, "real": float}
    return {key: parse[kind](variables.get(raw, raw)) for key, (kind, raw) in sparkle.RELEASE_KEYS.items()}


def add_release_updater_keys(app):
    """Give a packaging fixture the Release updater keys; signing it again is the caller's job."""
    plist = Path(app) / "Contents/Info.plist"
    info = plistlib.loads(plist.read_bytes())
    info.update(release_updater_keys())
    plist.write_bytes(plistlib.dumps(info))


class PackageReleaseUpdaterKeyTests(unittest.TestCase):
    def setUp(self):
        # Reuse the packaging harness by composition so its tests do not run twice.
        self.harness = automation_module("test_package_release").PackageReleaseTests()
        self.harness.setUp()
        self.addCleanup(self.harness.doCleanups)
        self.environment, self.trace = self.harness.mock_tools()
        self.plist = self.harness.app / "Contents/Info.plist"
        self.info = plistlib.loads(self.plist.read_bytes())

    def write_info(self, info):
        # The synthetic codesign accepts the edited bundle, as in the bundle-version test.
        self.plist.write_bytes(plistlib.dumps(info))

    def assert_refused_before_work(self, result, key):
        self.assertNotEqual(result.returncode, 0)
        self.assertIn(PLIST_ERROR, result.stderr)
        self.assertIn(key, result.stderr)
        self.assertFalse(self.trace.exists(), "no signing or notarization tool may run")
        self.harness.assert_no_artifacts()

    def test_the_keys_build_app_writes_pass_the_check(self):
        result = self.harness.run_script(notarize=True, environment=self.environment)
        self.assertNotIn(PLIST_ERROR, result.stderr)
        calls = [json.loads(line) for line in self.trace.read_text().splitlines()]
        self.assertTrue(any(call[:3] == ["xcrun", "notarytool", "submit"] for call in calls))
        if automation_module("test_package_release").SIGN_UPDATE.is_file():
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_wrong_updater_keys_are_refused_before_work_naming_the_key(self):
        other_key = base64.b64encode(bytes(range(1, 33))).decode("ascii")
        without_public_key = {key: value for key, value in self.info.items() if key != "SUPublicEDKey"}
        cases = (
            ("SUPublicEDKey", without_public_key),
            ("SUEnableAutomaticChecks", dict(self.info, SUEnableAutomaticChecks=True)),
            ("SUScheduledCheckInterval", dict(self.info, SUScheduledCheckInterval=3600)),
            ("SUPublicEDKey", dict(self.info, SUPublicEDKey=other_key)),
            ("SUFeedURL", dict(self.info, SUFeedURL="https://example.com/appcast.xml")),
            ("SURequireSignedFeed", dict(self.info, SURequireSignedFeed=False)),
            ("SUAutomaticallyUpdate", dict(self.info, SUAutomaticallyUpdate=True)),
            # Same value, other plist type: an integer is not a real, a string is not a bool.
            ("SUSignedFeedFailureExpirationInterval", dict(self.info, SUSignedFeedFailureExpirationInterval=0)),
            ("SUAllowsAutomaticUpdates", dict(self.info, SUAllowsAutomaticUpdates="false")),
            ("AskKeyLocalTesting", dict(self.info, AskKeyLocalTesting=True)),
            ("AskKeyE2ETesting", dict(self.info, AskKeyE2ETesting=False)),
            ("AskKeyRequiresDebugRunDirectory", dict(self.info, AskKeyRequiresDebugRunDirectory=True)),
            ("AskKeyAnything", dict(self.info, AskKeyAnything="synthetic")),
        )
        for key, info in cases:
            with self.subTest(key=key):
                self.write_info(info)
                self.assert_refused_before_work(
                    self.harness.run_script(notarize=True, environment=self.environment), key)

    def test_unnotarized_packaging_does_not_check_updater_keys(self):
        info = {key: value for key, value in self.info.items() if not key.startswith("SU")}
        self.write_info(dict(info, AskKeyLocalTesting=True))
        result = self.harness.run_script(environment=self.environment)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def run_with_build_script(self, transform):
        """Package with a copy of the scripts whose build-app.sh is transformed."""
        tree = self.harness.directory / "tree"
        shutil.rmtree(tree, ignore_errors=True)
        (tree / "scripts").mkdir(parents=True)
        (tree / "Sources/AskKeyBroker").mkdir(parents=True)
        for name in ("package-release.sh", "product-version.sh", "generate-appcast.py", "sparkle-public-key.txt"):
            shutil.copyfile(ROOT / "scripts" / name, tree / "scripts" / name)
        shutil.copyfile(ROOT / "Sources/AskKeyBroker/AskKeyVersion.swift",
                        tree / "Sources/AskKeyBroker/AskKeyVersion.swift")
        source = (ROOT / "scripts/build-app.sh").read_text(encoding="utf-8")
        (tree / "scripts/build-app.sh").write_text(transform(source), encoding="utf-8")
        command = ["bash", str(tree / "scripts/package-release.sh"), "--app", str(self.harness.app),
                   "--output", str(self.harness.output), *self.harness.appcast_arguments()]
        return subprocess.run(command, cwd=self.harness.directory, env=self.environment, text=True,
                              capture_output=True, timeout=120)

    def test_expected_keys_come_from_build_app(self):
        added = '    "SUScheduledCheckInterval integer 86400" \\\n    "SUFeedURL string'
        result = self.run_with_build_script(lambda source: source.replace('    "SUFeedURL string', added, 1))
        self.assert_refused_before_work(result, "is missing the updater key SUScheduledCheckInterval")
        result = self.run_with_build_script(
            lambda source: source.replace('    "SUEnableSystemProfiling bool false"\n', "", 1)
            .replace('    "SUAutomaticallyUpdate bool false" \\\n', '    "SUAutomaticallyUpdate bool false"\n', 1))
        self.assert_refused_before_work(result, "unexpected updater key SUEnableSystemProfiling")

    def test_an_unreadable_build_app_key_list_fails_closed(self):
        cases = (
            ("Release updater keys", lambda source: source.replace("  for entry in \\\n", "  for entry in\\\n", 1)),
            ("Release updater key SURequireSignedFeed",
             lambda source: source.replace('"SURequireSignedFeed bool true"', '"SURequireSignedFeed bool yes"', 1)),
            ("Release updater key SUPublicEDKey",
             lambda source: source.replace('"SUPublicEDKey string $SPARKLE_PUBLIC_KEY"',
                                           '"SUPublicEDKey string $SPARKLE_OTHER_KEY"', 1)),
        )
        for message, transform in cases:
            with self.subTest(message=message):
                result = self.run_with_build_script(transform)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn(f"Cannot read the {message} {SOURCE_ERROR}", result.stderr)
                self.assertFalse(self.trace.exists())
                self.harness.assert_no_artifacts()


if __name__ == "__main__":
    unittest.main()
