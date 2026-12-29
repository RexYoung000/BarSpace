"""One counter for stable and daily. Only 'next' edits Project.xcconfig.

python3 -B Scripts/build_number.py check
python3 -B Scripts/build_number.py next --track daily --expect 6
python3 -B Scripts/build_number.py next --track stable --expect 7

Run allocation in the authoritative checkout. A copied source tree has its
own counter. Publication must separately compare with the signed feeds.
"""
import argparse
import fcntl
import os
from pathlib import Path
import plistlib
import re
import stat
import struct
import tempfile
from typing import NamedTuple
from xml.parsers.expat import ExpatError

CONFIG = Path(__file__).resolve().parents[1] / "Config/Project.xcconfig"
KEYS = ("MARKETING_VERSION", "CURRENT_PROJECT_VERSION", "BARSPACE_BUILD_TRACK", "BARSPACE_BUILD_ITERATION")
TRACKS = ("stable", "daily")
MAX_BUILD = 2_147_483_647
FIRST_VERSION = (0, 1, 4)
FIRST_BUILD = 6
ASSIGNMENT = re.compile(r"^[ \t]*(" + "|".join(KEYS) + r")\b(.*)$", re.M)


class Build(NamedTuple):
    version: str
    number: str
    track: str
    iteration: str

    @property
    def components(self):
        return tuple(map(int, self.version.split(".")))

    def checked(self):
        if not re.fullmatch(r"(?:0|[1-9][0-9]*)(?:\.(?:0|[1-9][0-9]*)){2}", self.version):
            raise ValueError("MARKETING_VERSION must be three canonical decimal components")
        for key, value in ((KEYS[1], self.number), (KEYS[3], self.iteration)):
            if not re.fullmatch(r"[1-9][0-9]{0,9}", value) or int(value) > MAX_BUILD:
                raise ValueError(f"{key} must be 1..{MAX_BUILD} without leading zeros")
        if self.track not in TRACKS or (self.track == "stable") != (self.iteration == "1"):
            raise ValueError("Stable requires iteration 1 and daily requires iteration 2 or later")
        # Published 0.1.4 (build 5) is the logical iteration 1. Build 6 is
        # reserved for its first daily, so the next patch cannot start before 7.
        base = int(self.number) - int(self.iteration) + 1
        version = self.components
        patches = version[2] - FIRST_VERSION[2]
        if (version[:2] != FIRST_VERSION[:2] or patches < 0 or int(self.number) < FIRST_BUILD
                or (patches == 0 and base != FIRST_BUILD - 1)
                or (patches > 0 and base < FIRST_BUILD + patches)):
            raise ValueError("Inconsistent sequence from 0.1.4 (2) Daily, build 6")
        return self


def parse(text):
    fields = {}
    for match in ASSIGNMENT.finditer(text):
        key, rhs = match.groups()
        value = re.fullmatch(r"[ \t]*=[ \t]*([^/\s]+)[ \t]*(?://.*)?", rhs.rstrip("\r"))
        if key in fields or not value:
            raise ValueError(f"Duplicate, conditional or invalid assignment for {key}")
        fields[key] = value.group(1)
    for key in KEYS:
        if key not in fields:
            raise ValueError(f"Missing {key}")
    return Build(*(fields[key] for key in KEYS)).checked()


def read_config(path):
    if path.is_symlink() or not path.is_file():
        raise ValueError("Expected a regular Project.xcconfig")
    return parse(path.read_bytes().decode("utf-8"))


def successor(current, track=None, version=None):
    track = current.track if track is None else track
    if version is None:
        major, minor, patch = current.components
        version = f"{major}.{minor}.{patch + 1}" if track == "stable" else current.version
    iteration = "1" if track == "stable" else str(int(current.iteration) + 1)
    new = Build(version, str(int(current.number) + 1), track, iteration).checked()
    if track == "stable" and new.components != (*current.components[:2], current.components[2] + 1):
        raise ValueError("A stable build must increment the patch version by one")
    if track == "daily" and new.version != current.version:
        raise ValueError("A daily build must retain the marketing version")
    return new


def advance(path, *, version=None, track=None, expect=None):
    # Lock the actual file. A waiter may have opened the old inode before
    # os.replace, so it must retry under the lock on the current inode.
    while True:
        if path.is_symlink() or not path.is_file():
            raise ValueError("Expected a regular Project.xcconfig")
        with open(path, "rb", opener=lambda name, flags: os.open(name, flags | os.O_NOFOLLOW)) as source:
            fcntl.flock(source, fcntl.LOCK_EX)
            status = os.fstat(source.fileno())
            if not os.path.samestat(status, path.lstat()):
                continue
            original = source.read()
            text = original.decode("utf-8")
            current = parse(text)
            if expect is not None and expect != current.number:
                raise ValueError(f"Expected build {expect}, found {current.number}")
            new = successor(current, track, version)
            replacements = dict(zip(KEYS, new))

            def rewrite(match):
                return re.sub(r"(=[ \t]*)[^/\s]+", lambda m: m[1] + replacements[match[1]],
                              match[0], count=1)

            updated = ASSIGNMENT.sub(rewrite, text)
            if parse(updated) != new:
                raise ValueError("Invalid rewritten configuration")
            with tempfile.NamedTemporaryFile(dir=path.parent, delete=False) as output:
                temp = Path(output.name)
                try:
                    output.write(updated.encode("utf-8"))
                    output.flush()
                    os.fchmod(output.fileno(), stat.S_IMODE(status.st_mode))
                    os.fsync(output.fileno())
                    if not os.path.samestat(status, path.lstat()) or path.read_bytes() != original:
                        raise ValueError("Configuration changed during allocation")
                    os.replace(temp, path)
                finally:
                    temp.unlink(missing_ok=True)
            return new


def slices(data):
    """Yield thin Mach-O slices, including every architecture of a universal tool."""
    magic = data[:4]
    if magic not in (b"\xca\xfe\xba\xbe", b"\xca\xfe\xba\xbf"):
        yield data
        return
    count, = struct.unpack_from(">I", data, 4)
    entry = struct.Struct(">IIIII" if magic[-1] == 0xbe else ">IIQQII")
    if not count or 8 + count * entry.size > len(data):
        raise ValueError("Invalid universal binary")
    for index in range(count):
        _, _, start, size, *_ = entry.unpack_from(data, 8 + index * entry.size)
        if start + size > len(data):
            raise ValueError("Truncated Mach-O slice")
        yield data[start:start + size]


def embedded_info(data):
    # arm64 and x86_64 both use little-endian mach_header_64. Read the
    # declared section only, never a plist-like string elsewhere in the tool.
    magic, _, _, _, commands, length = struct.unpack_from("<6I", data)
    if magic != 0xfeedfacf or 32 + length > len(data):
        raise ValueError("Invalid 64-bit Mach-O header")
    offset = 32
    for _ in range(commands):
        cmd, size = struct.unpack_from("<II", data, offset)
        if size < 8 or offset + size > 32 + length:
            raise ValueError("Invalid Mach-O load command")
        if cmd == 0x19:  # LC_SEGMENT_64
            sections, = struct.unpack_from("<I", data, offset + 64)
            if 72 + 80 * sections > size:
                raise ValueError("Invalid Mach-O sections")
            for index in range(sections):
                name, segment, _, length_in_file, start = struct.unpack_from(
                    "<16s16sQQI", data, offset + 72 + index * 80)
                if name.rstrip(b"\0") == b"__info_plist" and segment.rstrip(b"\0") == b"__TEXT":
                    if start + length_in_file > len(data):
                        raise ValueError("Truncated embedded plist")
                    raw = data[start:start + length_in_file]
                    return plistlib.loads(raw if raw.startswith(b"bplist") else raw.rstrip(b"\0"))
        offset += size
    raise ValueError("Missing __TEXT,__info_plist")


def verify_product(app, expected):
    contents = app / "Contents"
    host = "app.barspace.mac"

    def check(info, identifier):
        required = {"CFBundleIdentifier": identifier, "CFBundleShortVersionString": expected.version,
                    "CFBundleVersion": expected.number}
        if identifier == host:
            required["BarSpaceBuildTrack"] = expected.track
            required["BarSpaceBuildIteration"] = expected.iteration
        for key, value in required.items():
            if not isinstance(info, dict) or info.get(key) != value:
                raise ValueError(f"{identifier}: expected {key} = {value}")

    check(plistlib.loads((contents / "Info.plist").read_bytes()), host)
    check(plistlib.loads((contents / "PlugIns/BarSpaceShare.appex/Contents/Info.plist").read_bytes()),
          host + ".share")
    for name, suffix in (("栏间网络统计", ".usage"), ("BarSpacePluginRunner", ".pluginrunner")):
        for data in slices((contents / "MacOS" / name).read_bytes()):
            check(embedded_info(data), host + suffix)


def main():
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    commands = parser.add_subparsers(dest="command", required=True)
    commands.add_parser("check")
    bump = commands.add_parser("next", allow_abbrev=False)
    bump.add_argument("--track", choices=TRACKS)
    bump.add_argument("--version")
    bump.add_argument("--expect", help="require this current build before incrementing")
    verify = commands.add_parser("verify")
    verify.add_argument("app", type=Path)
    verify.add_argument("version")
    verify.add_argument("number")
    verify.add_argument("track")
    verify.add_argument("iteration")
    args = parser.parse_args()
    if args.command == "next":
        build = advance(CONFIG, track=args.track, version=args.version, expect=args.expect)
    else:
        build = read_config(CONFIG)
        if args.command == "verify":
            expected = Build(args.version, args.number, args.track, args.iteration).checked()
            if build != expected:
                raise ValueError("Project version or track changed during the build")
            verify_product(args.app, expected)
    print(*build)


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, struct.error, plistlib.InvalidFileException, ExpatError) as error:
        raise SystemExit(f"Build number check failed: {error}")
