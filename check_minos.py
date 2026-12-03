"""Fails if any binary inside the app needs a macOS newer than the given version."""
import os
import re
import subprocess
import sys

app, limit = sys.argv[1], tuple(int(x) for x in sys.argv[2].split("."))
bad = []
checked = 0
for root, dirs, files in os.walk(app):
    for f in files:
        p = os.path.join(root, f)
        if os.path.islink(p):
            continue
        try:
            with open(p, "rb") as fh:
                magic = fh.read(4)
        except Exception:
            continue
        if magic not in (b"\xcf\xfa\xed\xfe", b"\xca\xfe\xba\xbe", b"\xce\xfa\xed\xfe"):
            continue
        out = subprocess.run(["otool", "-l", p], capture_output=True, text=True).stdout
        vers = re.findall(r"minos (\d+(?:\.\d+)*)", out) + re.findall(r"LC_VERSION_MIN_MACOSX\n.*\n\s*version (\d+(?:\.\d+)*)", out)
        checked += 1
        for v in vers:
            t = tuple(int(x) for x in v.split("."))
            if t > limit:
                bad.append((v, p))
print("Checked %d binaries" % checked)
for v, p in bad:
    print("TOO NEW", v, p)
sys.exit(1 if bad else 0)
