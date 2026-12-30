#!/usr/bin/env bash
# Verify every jniLibs artifact: aarch64, PIE/shared, bionic interp,
# 16 KB LOAD alignment, NEEDED libs resolvable (system or shipped).
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DIR="${1:-$ROOT/artifacts/jniLibs/arm64-v8a}"
fail=0
for f in "$DIR"/*.so; do
  [ -e "$f" ] || continue
  name="$(basename "$f")"; size="$(stat -c%s "$f")"
  gz="$(gzip -9 -c "$f" | wc -c)"
  type="$(readelf -h "$f" 2>/dev/null | awk -F: '/Type:/{gsub(/ /,"",$2);print $2}')"
  mach="$(readelf -h "$f" 2>/dev/null | awk -F: '/Machine:/{print $2}')"
  interp="$(readelf -l "$f" 2>/dev/null | grep -o 'Requesting program interpreter: [^]]*' || true)"
  # minimum LOAD alignment must be >= 0x4000
  minalign="$(readelf -lW "$f" 2>/dev/null | awk '$1=="LOAD"{print $NF}' | sort | head -1)"
  needed="$(readelf -d "$f" 2>/dev/null | grep -oE '\[lib[^]]+\]' | tr -d '[]' | tr '\n' ' ')"
  printf '%-28s %10s raw %10s gz  %-4s align=%s %s\n  needed: %s\n' \
    "$name" "$size" "$gz" "$type" "${minalign:-?}" "$interp" "$needed"
  case "$mach" in *AArch64*) ;; *) echo "  FAIL: not aarch64 ($mach)"; fail=1;; esac
  case "$minalign" in 0x4000|0x10000|0x200000) ;; *) echo "  FAIL: LOAD align $minalign < 16K"; fail=1;; esac
  if [ -n "$interp" ] && ! echo "$interp" | grep -q '/system/bin/linker64'; then
    echo "  FAIL: non-bionic interp"; fail=1; fi
  for n in $needed; do
    case "$n" in libc.so|libm.so|libdl.so|liblog.so|libandroid.so|libstdc++.so|libz.so) ;;
      *) [ -f "$DIR/$n" ] || { echo "  FAIL: NEEDED $n not shipped"; fail=1; };; esac
  done
done
echo "verify: $([ $fail = 0 ] && echo OK || echo FAILURES)"
exit $fail
