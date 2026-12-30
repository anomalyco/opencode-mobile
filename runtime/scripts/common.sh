#!/usr/bin/env bash
# Shared settings for SHΞN runtime builds. Source, don't execute.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck disable=SC1091
source "$ROOT/VERSIONS.env"
DL="$ROOT/downloads"; SRC="$ROOT/src"; OUT="$ROOT/artifacts"
JNILIBS="$OUT/jniLibs/arm64-v8a"; ASSETS="$OUT/assets"
mkdir -p "$DL" "$SRC" "$JNILIBS" "$ASSETS" "$ROOT/reports"
API="${ANDROID_API:-30}"
# NDK: $ANDROID_NDK_HOME, else the pinned download unpacked under downloads/
if [ -z "${ANDROID_NDK_HOME:-}" ]; then
  for d in "$DL"/android-ndk-*; do [ -d "$d/toolchains" ] && ANDROID_NDK_HOME="$d"; done
fi
: "${ANDROID_NDK_HOME:?set ANDROID_NDK_HOME or run scripts/fetch.sh first}"
TOOLCHAIN="$ANDROID_NDK_HOME/toolchains/llvm/prebuilt/linux-x86_64"
export PATH="$TOOLCHAIN/bin:$PATH"
export CC="aarch64-linux-android${API}-clang"
export CXX="aarch64-linux-android${API}-clang++"
export AR="llvm-ar" RANLIB="llvm-ranlib" STRIP="llvm-strip" LD="ld.lld"
# 16 KB page alignment (NDK r28 defaults to it; be explicit anyway) + PIE.
export CFLAGS="-O2 -fPIC -fPIE -DANDROID"
export LDFLAGS="-pie -Wl,-z,max-page-size=16384 -Wl,-z,common-page-size=16384 -Wl,-z,relro -Wl,-z,now"
HOST_TRIPLE="aarch64-linux-android"
log() { printf '\n== %s ==\n' "$*"; }
sha256_of() { sha256sum "$1" | awk '{print $1}'; }
# fetch <url> <file> <expected-sha256|TODO-FETCH>
fetch() {
  local url="$1" file="$DL/$2" want="$3"
  if [ ! -f "$file" ]; then curl -fL --retry 3 -o "$file.part" "$url" && mv "$file.part" "$file"; fi
  local got; got="$(sha256_of "$file")"
  echo "$2  sha256=$got  bytes=$(stat -c%s "$file")"
  if [ "$want" != "TODO-FETCH" ] && [ "$got" != "$want" ]; then
    echo "SHA256 MISMATCH for $2: want $want got $got" >&2; return 1
  fi
}
