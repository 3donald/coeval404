#!/bin/bash
# Runs the built app on tests/sample.pdf and checks what comes out.
set -uo pipefail
BIN="build/PDF Image Export.app/Contents/MacOS/PDFImageExport"
T="$(mktemp -d)"
FAIL=0
check() { if eval "$2"; then echo "PASS  $1"; else echo "FAIL  $1"; FAIL=1; fi; }
prop() { sips -g "$2" "$1" 2>/dev/null | awk -v k="$2:" '$1==k {print $2}'; }

echo "--- images"
"$BIN" --extract tests/sample.pdf "$T/img" 500 > "$T/log.txt"; RC=$?
cat "$T/log.txt"
check "exit ok" '[ $RC -eq 0 ]'
B="$T/img/sample"
check "6 pictures exported" '[ "$(ls "$T/img" | wc -l | tr -d " ")" = "6" ]'
check "no failures" '! grep -q "^FAIL" "$T/log.txt"'
check "flat box unticked" 'grep -q "^SKIP.*900x900.*flat" "$T/log.txt"'
check "small photo unticked" 'grep -q "^SKIP.*400x600.*small" "$T/log.txt"'
check "RGB JPEG copied untouched" 'grep -q "sample-p001-01.jpg.*1200x1500.*copy" "$T/log.txt"'
check "duplicate exported once" '[ "$(grep -c "1200x1500" "$T/log.txt")" = "1" ]'
for f in "$T"/img/*.jpg; do
  n="${f##*/}"
  check "$n is JPEG" '[ "$(prop "$f" format)" = "jpeg" ]'
  check "$n is RGB" '[ "$(prop "$f" space)" = "RGB" ]'
  check "$n is 72 dpi" '[ "$(prop "$f" dpiWidth | cut -d. -f1)" = "72" ]'
done
check "full size 1200x1500" '[ "$(prop "$B-p001-01.jpg" pixelWidth)x$(prop "$B-p001-01.jpg" pixelHeight)" = "1200x1500" ]'
check "full size CMYK 1000x1400" '[ "$(prop "$B-p002-01.jpg" pixelWidth)x$(prop "$B-p002-01.jpg" pixelHeight)" = "1000x1400" ]'
check "gray 900x1200" '[ "$(prop "$B-p003-03.jpg" pixelWidth)" = "900" ]'
check "indexed in form 700x900" 'grep -q "EXPORT.*700x900.*Indexed" "$T/log.txt"'
cyan() { read -r r g b <<< "$("$BIN" --avg "$1")"; echo "   avg $r $g $b"; [ "$r" -lt 90 ] && [ "$b" -gt 120 ] && [ "$b" -gt "$r" ]; }
check "CMYK Photoshop-style stays cyan" 'cyan "$B-p002-01.jpg"'
check "CMYK PDF-style stays cyan" 'cyan "$B-p002-02.jpg"'

echo "--- spreads"
"$BIN" --pages tests/sample.pdf "$T/spreads" spreads 150 | tee "$T/log2.txt"
check "2 spread files" '[ "$(ls "$T/spreads" | wc -l | tr -d " ")" = "2" ]'
S="$T/spreads/sample-spread-002-003.jpg"
check "spread is two pages wide" '[ "$(prop "$S" pixelWidth)x$(prop "$S" pixelHeight)" = "2500x1667" ]'
check "cover alone" '[ "$(prop "$T/spreads/sample-spread-001.jpg" pixelWidth)" = "1250" ]'
check "spread RGB 72 dpi" '[ "$(prop "$S" space)" = "RGB" ] && [ "$(prop "$S" dpiWidth | cut -d. -f1)" = "72" ]'
"$BIN" --pages tests/sample.pdf "$T/pages" single 150 > /dev/null
check "3 single pages" '[ "$(ls "$T/pages" | wc -l | tr -d " ")" = "3" ]'

echo "--- PDF already in spreads"
"$BIN" --pages tests/spreads.pdf "$T/sp2" spreads 150 | tee "$T/log3.txt"
check "3 files, one per spread" '[ "$(ls "$T/sp2" | wc -l | tr -d " ")" = "3" ]'
check "cover stays single width" '[ "$(prop "$T/sp2/spreads-spread-001.jpg" pixelWidth)" = "1250" ]'
check "spread stays one spread wide" '[ "$(prop "$T/sp2/spreads-spread-002-003.jpg" pixelWidth)x$(prop "$T/sp2/spreads-spread-002-003.jpg" pixelHeight)" = "2500x1667" ]'
check "second spread numbered 004-005" '[ -f "$T/sp2/spreads-spread-004-005.jpg" ]'
"$BIN" --pages tests/spreads.pdf "$T/sp3" single 150 > /dev/null
check "5 single pages from spreads" '[ "$(ls "$T/sp3" | wc -l | tr -d " ")" = "5" ]'
check "half spread is one page wide" '[ "$(prop "$T/sp3/spreads-page-003.jpg" pixelWidth)" = "1250" ]'

mkdir -p dist && cp "$T/img/sample-p002-01.jpg" "$T/img/sample-p002-02.jpg" "$T/img/sample-p003-03.jpg" "$S" dist/ 2>/dev/null
exit $FAIL
