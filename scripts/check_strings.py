#!/usr/bin/env python3
"""Checks the translations against the source: every text the app uses exists in every language,
nothing is left over, and the placeholders match in kind and order."""
import glob, os, plistlib, re, subprocess, sys

root = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..")
used = set()
for path in glob.glob(os.path.join(root, "Sources/Sheer/*.swift")):
    source = open(path, encoding="utf-8").read()
    for m in re.finditer(r'(?<![A-Za-z0-9_.])L\("((?:[^"\\]|\\.)*)"', source):
        used.add(m[1].replace('\\"', '"').replace("\\\\", "\\"))

def placeholders(text):
    return re.findall(r"%(?:\d+\$)?[-+0-9.]*([@dfs%])", text)

problems = 0
folders = sorted(glob.glob(os.path.join(root, "Localization/*.lproj")))
for folder in folders:
    language = os.path.basename(folder)[:-6]
    path = os.path.join(folder, "Localizable.strings")
    converted = subprocess.run(["plutil", "-convert", "xml1", "-o", "-", path], capture_output=True)
    if converted.returncode:
        print(f"{language}: {converted.stdout.decode().strip() or 'not a valid strings file'}")
        problems += 1
        continue
    table = plistlib.loads(converted.stdout)
    for key in sorted(used - set(table)):
        print(f"{language}: missing  {key!r}")
        problems += 1
    for key in sorted(set(table) - used):
        print(f"{language}: unused   {key!r}")
        problems += 1
    for key, text in table.items():
        if not text.strip() or placeholders(key) != placeholders(text):
            print(f"{language}: {key!r} does not match {text!r}")
            problems += 1
print(f"{len(folders)} languages, {len(used)} texts each: " + ("all complete" if not problems else f"{problems} problems"))
sys.exit(1 if problems else 0)
