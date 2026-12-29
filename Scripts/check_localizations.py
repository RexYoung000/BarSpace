"""Validate bilingual strings without opening an app or changing AppleLanguages."""
import json
from pathlib import Path
import re
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[1]
RESOURCES = ROOT / "Modules/Sources/BarSpaceCore/Resources"
LANGUAGES = ["zh-Hans", "en"]
PLACEHOLDER = re.compile(r"%%|%(?:\d+\$)?[-+ 0]*(?:\d+)?(?:\.\d+)?(?:ll|l|z)?[@diufg]")


def load(path):
    result = subprocess.check_output(["/usr/bin/plutil", "-convert", "json", "-o", "-", str(path)])
    entries = json.loads(result)
    keys = re.findall(r'^\s*"([^"]+)"\s*=', path.read_text(), re.MULTILINE)
    if len(keys) != len(entries) or any(not isinstance(v, str) or not v for v in entries.values()):
        raise ValueError(f"Duplicate, empty or invalid resource in {path.name}")
    return entries


def check():
    def plist(name):
        return json.loads(subprocess.check_output(["/usr/bin/plutil", "-convert", "json", "-o", "-", str(ROOT / "Config" / name)]))
    for name, label in [("App.plist", "栏间"), ("UsageInfo.plist", "栏间网络统计")]:
        values = plist(name)
        if any(values.get(key) != label for key in ("CFBundleName", "CFBundleDisplayName")):
            raise ValueError(f"Inconsistent system name in {name}")
    if plist("app.barspace.mac.usage.plist").get("BundleProgram") != "Contents/MacOS/栏间网络统计":
        raise ValueError("Incorrect background executable")
    tables = {}
    for language in LANGUAGES:
        values = {}
        for file in sorted((RESOURCES / (language + ".lproj")).glob("*.strings")):
            for key, value in load(file).items():
                if not key.startswith(file.stem + ".") or key in values:
                    raise ValueError(f"Invalid table or key {key}")
                values[key] = value
        for folder, key in [("App", "App.name"), ("Share", "Transfer.share.menuTitle")]:
            info = load(ROOT / folder / (language + ".lproj") / "InfoPlist.strings")
            if folder == "App":
                # macOS registration keeps its existing name. In-app branding follows the locale.
                if info.get("CFBundleName") != "栏间" or info["CFBundleDisplayName"] != "栏间":
                    raise ValueError(f"Incorrect system application name in {language}")
                if values[key] != {"zh-Hans": "栏间", "en": "BarSpace"}[language]:
                    raise ValueError(f"Incorrect localized application name in {language}")
                if language == "en" and any("栏间" in value for value in values.values()):
                    raise ValueError("Chinese application name in English interface strings")
            elif info["CFBundleDisplayName"] != values[key]:
                raise ValueError(f"{folder} name does not match {key} in {language}")
            for name, value in info.items():
                values[folder + ".plist." + name] = value
        tables[language] = values
    zh, en = (tables[language] for language in LANGUAGES)
    if zh.keys() != en.keys():
        raise ValueError(f"Different keys: {sorted(zh.keys() ^ en.keys())}")
    for key in zh:
        if PLACEHOLDER.findall(zh[key]) != PLACEHOLDER.findall(en[key]):
            raise ValueError(f"Different format specifiers in {key}")
    used = set()
    for directory in ["App", "Modules/Sources", "Share"]:
        for file in (ROOT / directory).rglob("*.swift"):
            source = file.read_text()
            used.update(re.findall(r'L10n\.(?:text|format)\("([\w.]+)"', source))
            if file == ROOT / "App/Awake/AwakeUpdateBridge.swift":
                # The embedded helper's installed filename is invariant across locales.
                source = source.replace('appendingPathComponent("栏间网络统计")', 'helperPath()', 1)
            if directory in ["App", "Share"] and re.search(r'"[^"\n]*[\u4e00-\u9fff]', source):
                raise ValueError(f"User-facing Chinese literal in {file.relative_to(ROOT)}")
    if used - zh.keys():
        raise ValueError(f"Missing strings: {sorted(used - zh.keys())}")
    print(f"PASS zh-Hans + en · {len(zh)} keys including InfoPlist · {len(used)} referenced strings")


if __name__ == "__main__":
    try:
        check()
    except (KeyError, ValueError, OSError, subprocess.CalledProcessError) as error:
        sys.exit(str(error))
