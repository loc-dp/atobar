#!/usr/bin/env python3
"""Lists user-facing strings that have no Vietnamese translation yet.

    python3 Scripts/check-strings.py

Keys come from three places: SwiftUI literals (Text("..."), Button("..."), ...), which the
Swift compiler extracts, L("...") / LF("...") calls in the sources, and the literals of the
Shortcuts actions in Sources/AtoBar (Summary(...), IntentDescription(...), title: and
description: parameters, and the display names of actions and enum cases). Strings shown
through component parameters (titles, labels) are passed through L() at display time, so
add them to vi.lproj by hand when you add new ones.
"""
import glob
import json
import os
import re
import subprocess
import sys
import tempfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
VI = os.path.join(ROOT, "Bundle/Localization/vi.lproj/Localizable.strings")


def strings_keys(path):
    out = subprocess.run(["plutil", "-convert", "json", "-o", "-", path], capture_output=True, check=True)
    return set(json.loads(out.stdout))


def extracted_keys():
    keys = []
    with tempfile.TemporaryDirectory() as tmp:
        # Touch UI sources so the compiler re-emits their strings.
        for f in glob.glob(os.path.join(ROOT, "Sources/MenuUI/*.swift")):
            os.utime(f, None)
        subprocess.run(
            ["swift", "build", "-Xswiftc", "-emit-localized-strings",
             "-Xswiftc", "-emit-localized-strings-path", "-Xswiftc", tmp],
            cwd=ROOT, check=True, capture_output=True,
        )
        for f in sorted(glob.glob(os.path.join(tmp, "*.stringsdata"))):
            for table in json.load(open(f)).get("tables", {}).values():
                keys += [e["key"] for e in table]
    pattern = re.compile(r'\bLF?\(\s*"((?:[^"\\]|\\.)*)"')
    for f in sorted(glob.glob(os.path.join(ROOT, "Sources/**/*.swift"), recursive=True)):
        if "Preview" in f:
            continue
        keys += [m.group(1).replace('\\"', '"') for m in pattern.finditer(open(f).read())]
    for f in sorted(glob.glob(os.path.join(ROOT, "Sources/AtoBar/*.swift"))):
        keys += intent_keys(open(f).read())
    return list(dict.fromkeys(keys))


INTENT_LITERAL = re.compile(
    r'(?:\bSummary\(|\bIntentDescription\(|\btitle:\s*|\bdescription:\s*'
    r'|(?:LocalizedStringResource|TypeDisplayRepresentation)\s*=\s*|^\s*\.\w+:\s*)'
    r'"((?:[^"\\]|\\.)*)"', re.M)


def intent_keys(source):
    """The literals Shortcuts shows. A summary's \\(\\.$name) is the key's ${name}."""
    keys = []
    for m in INTENT_LITERAL.finditer(source):
        text = re.sub(r'\\\(\\\.\$(\w+)\)', r'${\1}', m.group(1)).replace('\\"', '"')
        keys.append(text)
    return keys


def needs_translation(key):
    # Pure formats, numbers, symbols and brand names stay as they are.
    stripped = re.sub(r"%(\d+\$)?[-+ 0#]*\d*(\.\d+)?(lld|ld|d|@|f|lf|%)", "", key)
    return re.search(r"[A-Za-z]{2}", stripped) and key not in {"AtoBar", "macOS", "GPU", "CPU", "rpm", "Bundle/Fonts", "Fonts"} \
        and not key.startswith(("BeVietnamPro", "x-apple", "/")) and key != "MMMM yyyy"


missing = [k for k in extracted_keys() if needs_translation(k) and k not in strings_keys(VI)]
for k in missing:
    print(k)
print(f"{len(missing)} untranslated", file=sys.stderr)
sys.exit(1 if missing else 0)
