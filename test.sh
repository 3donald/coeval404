#!/bin/bash
# Runs the built app on synthetic workbooks and checks the CSV files.
set -uo pipefail
BIN="build/Excel to CSV.app/Contents/MacOS/ExcelToCSV"
T="$(mktemp -d)"; FAIL=0
check() { if eval "$2"; then echo "PASS  $1"; else echo "FAIL  $1"; FAIL=1; fi; }
mkdir "$T/a" "$T/b" "$T/c" "$T/d"
"$BIN" --convert tests/sample.xlsx "$T/a" , | tee "$T/log"
A="$T/a/sample CSV"
check "two files, empty sheet skipped" '[ "$(ls "$A" | wc -l | tr -d " ")" = "2" ]'
check "cells identical (comma)" 'python3 tests/check.py "$A/Products.csv" ,'
check "sheet with slash, merged cell" 'grep -q "^,merged," "$A/Rent - prices.csv" && grep -q "^,3 days,45" "$A/Rent - prices.csv"'
check "picture counted" 'grep -q "PICTURES 1" "$T/log"'
"$BIN" --convert tests/sample.xlsx "$T/a" , > /dev/null
check "nothing overwritten" '[ -d "$T/a/sample CSV 2" ]'
"$BIN" --convert tests/sample.xlsx "$T/b" ";"
check "cells identical (semicolon)" 'python3 tests/check.py "$T/b/sample CSV/Products.csv" ";"'
"$BIN" --convert tests/single.xlsx "$T/c" ,
check "single sheet makes one file" '[ -f "$T/c/single.csv" ]'
python3 tests/heavy.py "$T/Descrizione items x website.xlsx"; ls -lh "$T"/*.xlsx
SUM="$(shasum "$T/Descrizione items x website.xlsx")"
time "$BIN" --convert "$T/Descrizione items x website.xlsx" "$T/d" ,
check "110 MB file identical" 'python3 tests/check.py "$T/d/Descrizione items x website CSV/Products.csv" ,'
check "original untouched" '[ "$SUM" = "$(shasum "$T/Descrizione items x website.xlsx")" ]'
echo "not excel" > "$T/x.xlsx"
check "wrong file refused" '! "$BIN" --convert "$T/x.xlsx" "$T/d" , | tee /dev/stderr | grep -q OK'
exit $FAIL
