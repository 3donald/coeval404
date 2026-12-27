import csv, json, sys
f, sep = sys.argv[1], sys.argv[2]
raw = open(f, "rb").read()
assert raw.startswith(b"\xef\xbb\xbf"), "BOM"
got = list(csv.reader(open(f, encoding="utf-8-sig", newline=""), delimiter=sep))
exp = json.load(open("tests/expected.json"))
for g, e in zip(got, exp):
    if g != e: print("GOT", g, "\nEXP", e)
sys.exit(got != exp)
