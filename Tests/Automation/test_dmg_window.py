"""Check the Finder window layout that a packaged release image carries."""

import importlib.util
import json
import os
from pathlib import Path
import plistlib
import shutil
import struct
import subprocess
import unittest

ROOT = Path(__file__).resolve().parents[2]
MAC_EPOCH = 2082844800


def packaging():
    path = ROOT / "Tests/Automation/test_package_release.py"
    specification = importlib.util.spec_from_file_location("test_package_release_fixture", path)
    module = importlib.util.module_from_spec(specification)
    specification.loader.exec_module(module)
    return module


def read_layout(data):
    """Read a one-page .DS_Store the way Finder does, starting from its header."""
    header, magic, root, size, root_again = struct.unpack_from(">I4sIII", data)
    assert (header, magic, root) == (1, b"Bud1", root_again)
    blocks = data[4:]
    table = blocks[root:root + size]
    count, = struct.unpack_from(">I", table)
    addresses = struct.unpack_from(f">{count}I", table, 8)
    position = 8 + 4 * 256
    assert struct.unpack_from(">I", table, position) == (1,)
    assert table[position + 4:position + 9] == b"\x04DSDB"
    directory, = struct.unpack_from(">I", table, position + 9)
    position += 13
    # The allocated and the free blocks fill the address space without overlap.
    spans = [(0, 32)] + [(address & ~31, 1 << (address & 31)) for address in addresses]
    for width in range(32):
        free, = struct.unpack_from(">I", table, position)
        spans += [(offset, 1 << width) for offset in struct.unpack_from(f">{free}I", table, position + 4)]
        position += 4 + 4 * free
    end = 0
    for offset, length in sorted(spans):
        assert offset == end
        end += length
    assert end == 1 << 31
    leaf, levels, total, nodes, page = struct.unpack_from(">IIIII", blocks, addresses[directory] & ~31)
    assert (levels, nodes, page) == (0, 1, 4096)
    position = addresses[leaf] & ~31
    assert struct.unpack_from(">II", blocks, position) == (0, total)
    position += 8
    records = {}
    for _ in range(total):
        length, = struct.unpack_from(">I", blocks, position)
        name = blocks[position + 4:position + 4 + 2 * length].decode("utf-16-be")
        position += 4 + 2 * length
        code, kind = blocks[position:position + 4].decode(), blocks[position + 4:position + 8]
        position += 8
        length = 4
        if kind == b"blob":
            length, = struct.unpack_from(">I", blocks, position)
            position += 4
        records[name, code] = blocks[position:position + length]
        position += length
    return records


def read_alias(data):
    size, version = struct.unpack_from(">HH", data, 4)
    assert (size, version) == (len(data), 2)
    fields = struct.unpack_from(">h28pI2shI64pII", data, 8)
    tags, position = {}, 150
    while True:
        tag, length = struct.unpack_from(">hH", data, position)
        if tag == -1:
            return fields, tags
        tags[tag] = data[position + 4:position + 4 + length]
        position += 4 + length + length % 2


class DMGWindowTests(unittest.TestCase):
    def setUp(self):
        self.packaging = packaging().PackageReleaseTests("run_script")
        self.packaging.setUp()
        self.addCleanup(self.packaging.doCleanups)

    def test_packaged_image_opens_as_a_laid_out_window(self):
        harness = self.packaging
        icon = harness.app / "Contents/Resources/AppIcon.icns"
        icon.write_bytes(b"synthetic icon")
        subprocess.run(["codesign", "--force", "--sign", "-", str(harness.app)], check=True, capture_output=True)
        result = harness.run_script()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(list(harness.scratch.iterdir()), [])
        volume = harness.directory / "mounted"
        volume.mkdir()
        harness.attach_image(harness.output / f"AskKey-{harness.version}-unnotarized.dmg", volume)
        try:
            # Nothing else: a writable volume can collect logs and trash from the Mac that opened it.
            self.assertEqual({path.name for path in volume.iterdir()},
                             {"Ask Key.app", "Applications", ".background", ".DS_Store", ".VolumeIcon.icns"})
            self.assertEqual([path.name for path in (volume / ".background").iterdir()], ["background.jpg"])
            subprocess.run(["codesign", "--verify", "--strict", "--deep", str(volume / "Ask Key.app")],
                           check=True, capture_output=True)
            information = subprocess.run(["diskutil", "info", "-plist", str(volume)], check=True, capture_output=True)
            self.assertEqual(plistlib.loads(information.stdout)["VolumeName"], "Ask Key")
            data = (volume / ".DS_Store").read_bytes()
            picture = volume / ".background/background.jpg"
            self.assertEqual(picture.read_bytes(), (ROOT / "assets/dmg/background.jpg").read_bytes())
            numbers = picture.stat().st_ino, picture.parent.stat().st_ino
            created = int(volume.stat().st_birthtime) + MAC_EPOCH
            self.assertEqual((volume / ".VolumeIcon.icns").read_bytes(), b"synthetic icon")
            information = subprocess.run(["xattr", "-px", "com.apple.FinderInfo", str(volume)],
                                         check=True, capture_output=True, text=True).stdout
            self.assertEqual(bytes.fromhex("".join(information.split()))[8:10], b"\x04\x00")
        finally:
            harness.eject_image(volume)

        records = read_layout(data)
        window = plistlib.loads(records[".", "bwsp"])
        self.assertEqual(window["WindowBounds"], "{{200, 140}, {720, 504}}")
        for bar in ("ShowSidebar", "ShowToolbar", "ShowStatusBar", "ShowPathbar", "ShowTabView"):
            self.assertIs(window[bar], False)
        self.assertEqual(records[".", "icvl"], b"icnv")
        view = plistlib.loads(records[".", "icvp"])
        self.assertEqual((view["backgroundType"], view["iconSize"], view["arrangeBy"]), (2, 112.0, "none"))
        positions = {name: struct.unpack_from(">II", value)
                     for (name, code), value in records.items() if code == "Iloc"}
        self.assertEqual(positions.pop("Ask Key.app"), (242, 214))
        self.assertEqual(positions.pop("Applications"), (482, 214))
        self.assertEqual(set(positions), {".background", ".DS_Store", ".VolumeIcon.icns", ".fseventsd"})
        self.assertTrue(all(top > 504 for _, top in positions.values()), positions)

        # Finder finds the picture by the volume's name and date and the file's number.
        fields, tags = read_alias(view["backgroundImageAlias"])
        _, name, date, system, _, folder, file, number, _ = fields
        self.assertEqual((name, date, system, file), (b"Ask Key", created, b"H+", b"background.jpg"))
        self.assertEqual((number, folder), numbers)
        self.assertEqual(tags[18], b"/.background/background.jpg")
        self.assertEqual(tags[19], b"/Volumes/Ask Key")
        # Tag 20 would hold an alias of the image file, with its path on this Mac.
        self.assertNotIn(20, tags)
        for text in (str(harness.directory), str(Path.home()), "/private", "/Users", harness.scratch.name):
            for encoding in ("utf-8", "utf-16-be"):
                self.assertNotIn(text.encode(encoding), data)

    def test_the_picture_covers_the_window_at_two_pixels_a_point(self):
        output = subprocess.run(["sips", "-g", "pixelWidth", "-g", "pixelHeight", "-g", "dpiWidth", "-g", "dpiHeight",
                                 str(ROOT / "assets/dmg/background.jpg")], check=True, capture_output=True, text=True).stdout
        values = {key.strip(): float(value) for key, value in
                  (line.split(":") for line in output.splitlines() if line.startswith("  "))}
        self.assertEqual(values, {"pixelWidth": 1440, "pixelHeight": 952, "dpiWidth": 144, "dpiHeight": 144})

    def test_a_failed_layout_step_publishes_nothing(self):
        environment, trace = self.packaging.mock_tools()
        for failure, message in (("dmg-attach", "Cannot open the DMG to lay out its window"),
                                 ("dmg-convert", "Cannot compress the DMG")):
            with self.subTest(failure=failure):
                trace.unlink(missing_ok=True)
                environment["PACKAGE_TEST_FAILURE"] = failure
                result = self.packaging.run_script(environment=environment)
                self.assertEqual(result.returncode, 1)
                self.assertIn(message, result.stderr)
                calls = [json.loads(line) for line in trace.read_text().splitlines()]
                self.assertEqual([call[1] for call in calls if call[0] == "hdiutil"][-1], failure.removeprefix("dmg-"))
                self.packaging.assert_no_artifacts()

    def test_a_volume_that_stays_attached_is_not_deleted(self):
        environment, _ = self.packaging.mock_tools()
        environment["PACKAGE_TEST_FAILURE"] = "dmg-detach"
        result = self.packaging.run_script(environment=environment)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Cannot detach", result.stderr)
        self.assertFalse(self.packaging.output.exists())
        work, = self.packaging.scratch.iterdir()
        self.assertTrue((work / "volume/Ask Key.app/Contents/Info.plist").is_file())

    def test_a_volume_without_the_picture_is_refused(self):
        volume = self.packaging.directory / "volume"
        shutil.copytree(self.packaging.app, volume / "Ask Key.app")
        os.symlink("/Applications", volume / "Applications")
        result = subprocess.run(["python3", str(ROOT / "scripts/dmg-window.py"), str(volume), "Ask Key"],
                                capture_output=True, text=True)
        self.assertEqual(result.returncode, 1)
        self.assertIn("the volume has no .background/background.jpg", result.stderr)
        self.assertFalse((volume / ".DS_Store").exists())


if __name__ == "__main__":
    unittest.main()
