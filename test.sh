#!/bin/bash
# Prova l'app su file veri: attributi di download, docx e PDF con autore.
set -uo pipefail
BIN="build/Remove Web Metadata.app/Contents/MacOS/RemoveWebMetadata"
T="$(mktemp -d)/Download di prova"
mkdir -p "$T/sottocartella"
FAIL=0
check() { if eval "$2"; then echo "PASS  $1"; else echo "FAIL  $1"; FAIL=1; fi; }
has() { xattr "$1" 2>/dev/null | grep -Eq "$2"; }

echo ciao > "$T/file scaricato.txt"
cp "$T/file scaricato.txt" "$T/sottocartella/annidato.txt"
python3 tests/make_samples.py "$T"
cp "$T/rivista prova.pdf" "$T/.rivista originale"
for f in "$T/file scaricato.txt" "$T/sottocartella/annidato.txt" "$T/documento prova.docx" "$T/scheda prova.pdf" "$T"; do
  xattr -w com.apple.quarantine "0083;5f000000;Safari;ABC" "$f"
  xattr -w com.apple.metadata:kMDItemWhereFroms "https://example.com/x" "$f"
  xattr -w com.apple.metadata:kMDItemDownloadedDate "2024" "$f"
done
xattr -w com.apple.metadata:_kMDItemUserTags "Rosso" "$T/documento prova.docx"
check "prima: quarantena presente" 'has "$T/file scaricato.txt" quarantine'

echo "--- prima passata"
"$BIN" --clean "$T"; echo "exit $?"

for f in "$T/file scaricato.txt" "$T/sottocartella/annidato.txt" "$T/documento prova.docx" "$T/scheda prova.pdf" "$T"; do
  check "nessun dato di download: ${f##*/}" '! has "$f" "quarantine|WhereFroms|DownloadedDate"'
done
check "tag del Finder conservato" 'has "$T/documento prova.docx" _kMDItemUserTags'
check "docx integro" 'unzip -tqq "$T/documento prova.docx"'
check "docx senza autore" '! unzip -p "$T/documento prova.docx" docProps/core.xml | grep -q "Mario Rossi"'
check "docx senza titolo" '! unzip -p "$T/documento prova.docx" docProps/core.xml | grep -q "Titolo Segreto"'
check "docx senza descrizione" '! unzip -p "$T/documento prova.docx" docProps/core.xml | grep -q "due righe"'
check "docx senza azienda" '! unzip -p "$T/documento prova.docx" docProps/app.xml | grep -q "ACME"'
check "docx data creazione conservata" 'unzip -p "$T/documento prova.docx" docProps/core.xml | grep -q "2024-01-01"'
check "docx testo conservato" 'unzip -p "$T/documento prova.docx" word/document.xml | grep -q "Testo di prova"'
check "pdf senza autore" '! grep -a -q "Mario Rossi" "$T/scheda prova.pdf"'
check "pdf senza titolo" '! grep -a -q "Titolo Segreto" "$T/scheda prova.pdf"'
check "pdf senza InDesign" '! grep -a -q "InDesign" "$T/scheda prova.pdf"'
check "pdf senza Adobe PDF Library" '! grep -a -q "Adobe PDF Library" "$T/scheda prova.pdf"'
check "pdf senza software di codifica" '! grep -a -q "/Producer" "$T/scheda prova.pdf"'
check "pdf gia pulito: firma macOS tolta" '! grep -a -q "Quartz" "$T/gia pulito.pdf"'
check "pdf gia pulito: data creazione conservata" 'grep -a -q "D:20240101" "$T/gia pulito.pdf"'
check "pdf gia pulito ancora apribile" 'qlmanage -t -o /tmp "$T/gia pulito.pdf" >/dev/null 2>&1'
check "pdf ancora apribile" 'mdls "$T/scheda prova.pdf" >/dev/null 2>&1 && qlmanage -t -o /tmp "$T/scheda prova.pdf" >/dev/null 2>&1'
R="$T/rivista prova.pdf"
check "rivista: stesso peso dopo la pulizia" '[ "$(stat -f%z "$R")" = "$(stat -f%z "$T/.rivista originale")" ]'
check "rivista: immagine intatta" '[ "$(cmp -l "$R" "$T/.rivista originale" | wc -l)" -lt 2000 ]'
check "rivista: senza autori" '! grep -a -q -E "Mario Rossi|Luigi Verdi" "$R"'
check "rivista: senza InDesign e Distiller" '! grep -a -q -E "InDesign|Distiller|ACME" "$R"'
check "rivista: senza XMP" '! grep -a -q "x:xmpmeta" "$R"'
check "rivista: segnalibro conservato" 'grep -a -q "Capitolo Uno" "$R"'
check "rivista: date conservate" 'grep -a -q "D:20240101" "$R" && grep -a -q "D:20240202" "$R"'
check "rivista ancora apribile" 'qlmanage -t -o /tmp "$R" >/dev/null 2>&1'
echo "--- metadati PDF dopo la pulizia"; mdls -name kMDItemAuthors -name kMDItemCreator -name kMDItemEncodingApplications -name kMDItemTitle "$T/scheda prova.pdf" || true
strings "$T/scheda prova.pdf" | grep -E "Producer|Creator|Author" || true

echo "--- seconda passata (deve essere vuota)"
OUT2="$("$BIN" --clean "$T")"; echo "$OUT2"
check "seconda passata senza modifiche" '[ -z "$OUT2" ]'

exit $FAIL
