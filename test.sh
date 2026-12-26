#!/bin/bash
# 1) every binary inside the app must run on macOS 11 (Big Sur)
# 2) the frozen app runs its self-test: ffmpeg, stills, MP4/GIF export, window, playback
set -uo pipefail
APP="build/app/Video Stills.app"
fail=0
echo "== minimum macOS of the binaries in the app"
while IFS= read -r -d '' f; do
  if file "$f" | grep -q "Mach-O"; then
    v=$(otool -l "$f" 2>/dev/null | awk '/LC_BUILD_VERSION/{b=1} b&&/minos/{print $2; exit} /LC_VERSION_MIN_MACOSX/{m=1} m&&/version/{print $2; exit}')
    arch=$(lipo -archs "$f" 2>/dev/null)
    echo "$v  $arch  ${f#$APP/}"
    if [ -n "$v" ]; then
      major=${v%%.*}
      if [ "$major" -gt 11 ]; then echo "  -> too new for Big Sur"; fail=1; fi
    fi
    case "$arch" in *x86_64*) ;; *) echo "  -> no Intel code"; fail=1;; esac
  fi
done < <(find "$APP/Contents" -type f -print0)
echo "== self-test"
out=$(VIDEO_STILLS_SELFTEST="$PWD/build/selftest" VIDEO_STILLS_SELFTEST_YOUTUBE="https://www.youtube.com/watch?v=aqz-KE-bpKQ" "$APP/Contents/MacOS/Video Stills" 2>&1)
code=$?
echo "$out"
[ -f build/selftest/report.txt ] && out="$out
$(cat build/selftest/report.txt)"
grep -q FAIL build/selftest/report.txt 2>/dev/null && fail=1
[ -f build/selftest/report.txt ] || { echo "no self-test report"; fail=1; }
[ $code -eq 0 ] || fail=1
echo "$out" | grep "ffmpeg found" | grep -q "imageio_ffmpeg\|_internal\|Frameworks" || { echo "ffmpeg is not the bundled one"; fail=1; }
exit $fail
