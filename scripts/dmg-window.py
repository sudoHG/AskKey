#!/usr/bin/env python3
"""Lay out the Finder window of the release disk image.

usage: dmg-window.py <mounted writable volume> <volume name>

The volume holds "Ask Key.app", "Applications" and .background/background.jpg.
Finder reads the layout from .DS_Store at the volume's root. This writes that
file directly, so packaging neither drives Finder nor needs a third-party
package. Nothing in it names the Mac or the folder where the image was built.
"""
import os
import plistlib
import struct
import subprocess
import sys
from pathlib import Path

BACKGROUND = ".background/background.jpg"
# x, y, width, height with the title bar. The picture is 720 x 476 points: it
# fills the window without Finder's path and status bars, and with them the
# paper and its seal still show. Finder shows them to people who turned them on.
WINDOW = (200, 140, 720, 504)
ICON_SIZE = 112
POSITIONS = {
    "Ask Key.app": (242, 214),
    "Applications": (482, 214),
    # For people who show hidden files: below the visible part of the window.
    ".background": (120, 900),
    ".DS_Store": (260, 900),
    ".VolumeIcon.icns": (400, 900),
    ".fseventsd": (540, 900),
}
MAC_EPOCH = 2082844800  # seconds from 1904 to 1970


def alias(volume, label):
    """An alias record for the background picture, relative to the volume."""
    picture = volume / BACKGROUND
    name, folder = picture.name.encode("ascii"), picture.parent.name.encode("ascii")
    root, parent, item = volume.stat(), picture.parent.stat(), picture.stat()
    label_bytes = label.encode("ascii")
    created, volume_created = (int(s.st_birthtime) + MAC_EPOCH for s in (item, root))
    record = struct.pack(
        ">h28pI2shI64pII4s4shhI2s10s", 0, label_bytes, volume_created, b"H+", 0,
        parent.st_ino, name, item.st_ino, created, b"\0" * 4, b"\0" * 4, -1, -1, 0, b"\0" * 2, b"\0" * 10)

    def text(value):
        return struct.pack(">H", len(value)) + value.encode("utf-16-be")

    tags = [
        (0, folder),
        (1, struct.pack(">I", parent.st_ino)),
        (2, b":".join([label_bytes, folder, name])),
        (14, text(picture.name)),
        (15, text(label)),
        (16, struct.pack(">Q", volume_created << 16)),
        (17, struct.pack(">Q", created << 16)),
        (18, b"/" + BACKGROUND.encode("ascii")),
        (19, b"/Volumes/" + label_bytes),
    ]
    for tag, data in tags:
        record += struct.pack(">hH", tag, len(data)) + data + b"\0" * (len(data) % 2)
    record += struct.pack(">hH", -1, 0)
    return struct.pack(">4shh", b"\0" * 4, len(record) + 8, 2) + record


def records(volume, label):
    x, y, width, height = WINDOW
    window = {
        "ContainerShowSidebar": False, "ShowPathbar": False, "ShowSidebar": False, "ShowStatusBar": False,
        "ShowTabView": False, "ShowToolbar": False, "SidebarWidth": 0,
        "WindowBounds": f"{{{{{x}, {y}}}, {{{width}, {height}}}}}",
    }
    view = {
        "viewOptionsVersion": 1, "arrangeBy": "none", "backgroundType": 2, "backgroundImageAlias": alias(volume, label),
        "backgroundColorRed": 1.0, "backgroundColorGreen": 1.0, "backgroundColorBlue": 1.0,
        "gridOffsetX": 0.0, "gridOffsetY": 0.0, "gridSpacing": 100.0, "iconSize": float(ICON_SIZE),
        "labelOnBottom": True, "scrollPositionX": 0.0, "scrollPositionY": 0.0,
        "showIconPreview": False, "showItemInfo": False, "textSize": 13.0,
    }

    def blob(data):
        return b"blob" + struct.pack(">I", len(data)) + data

    entries = [
        (".", b"bwsp", blob(plistlib.dumps(window, fmt=plistlib.FMT_BINARY))),
        (".", b"icvl", b"type" + b"icnv"),
        (".", b"icvp", blob(plistlib.dumps(view, fmt=plistlib.FMT_BINARY))),
        (".", b"vSrn", b"long" + struct.pack(">I", 1)),
    ]
    for name, (left, top) in POSITIONS.items():
        entries.append((name, b"Iloc", blob(struct.pack(">IIII", left, top, 0xFFFFFFFF, 0xFFFF0000))))
    entries.sort(key=lambda entry: (entry[0].lower(), entry[1]))
    return [struct.pack(">I", len(name)) + name.encode("utf-16-be") + code + data for name, code, data in entries]


class Buddy:
    """The buddy allocator that a .DS_Store file describes itself with."""

    def __init__(self):
        self.free = [[] for _ in range(32)]
        self.free[31] = [0]

    def allocate(self, size):
        width = max(5, (size - 1).bit_length())
        source = next(w for w in range(width, 32) if self.free[w])
        offset = self.free[source].pop(0)
        while source > width:
            source -= 1
            self.free[source].append(offset + (1 << source))
        return offset, width


def ds_store(entries):
    leaf = struct.pack(">II", 0, len(entries)) + b"".join(entries)
    if len(leaf) > 4096:
        raise SystemExit("Error: the window layout does not fit one page")
    master = struct.pack(">IIIII", 2, 0, len(entries), 1, 4096)
    buddy = Buddy()
    buddy.allocate(32)  # the header
    blocks = [buddy.allocate(2048), buddy.allocate(len(master)), buddy.allocate(4096)]
    root = struct.pack(">II", len(blocks), 0)
    root += b"".join(struct.pack(">I", offset | width) for offset, width in blocks) + b"\0" * 4 * (256 - len(blocks))
    root += struct.pack(">I", 1) + b"\x04DSDB" + struct.pack(">I", 1)
    for offsets in buddy.free:
        root += struct.pack(f">I{len(offsets)}I", len(offsets), *offsets)
    data = bytearray(max(offset + (1 << width) for offset, width in blocks))
    for (offset, _), content in zip(blocks, (root, master, leaf)):
        data[offset:offset + len(content)] = content
    data[:32] = struct.pack(">4sIII16s", b"Bud1", blocks[0][0], 2048, blocks[0][0], b"\0" * 16)
    return struct.pack(">I", 1) + bytes(data)


def main():
    if len(sys.argv) != 3:
        raise SystemExit("usage: dmg-window.py <mounted writable volume> <volume name>")
    volume, label = Path(sys.argv[1]).resolve(), sys.argv[2]
    for name in ("Ask Key.app", "Applications", BACKGROUND):
        if not os.path.lexists(volume / name):
            raise SystemExit(f"Error: the volume has no {name}")
    if (volume / ".VolumeIcon.icns").is_file():
        # Finder uses the icon only when the root folder says that it has one.
        subprocess.run(["xattr", "-wx", "com.apple.FinderInfo", "00" * 8 + "0400" + "00" * 22, str(volume)], check=True)
    (volume / ".DS_Store").write_bytes(ds_store(records(volume, label)))


if __name__ == "__main__":
    main()
