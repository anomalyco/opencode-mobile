#!/usr/bin/env bash
# Download every pinned input into downloads/ and verify SHA-256.
# Prints a table to paste back into VERSIONS.env for TODO-FETCH entries;
# a TODO-FETCH hash is recorded, never silently trusted for release.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"; source "$ROOT/VERSIONS.env"
DL="$ROOT/downloads"; mkdir -p "$DL"
fetch() { # url file sha256
  [ -f "$DL/$2" ] || { curl -fL --retry 3 -o "$DL/$2.part" "$1" && mv "$DL/$2.part" "$DL/$2"; }
  local got; got="$(sha256sum "$DL/$2" | awk '{print $1}')"
  printf '%-55s %12s  %s\n' "$2" "$(stat -c%s "$DL/$2")" "$got"
  if [ "$3" != "TODO-FETCH" ] && [ "$got" != "$3" ]; then
    echo "SHA256 MISMATCH $2 want=$3" >&2; exit 1; fi
}
fetch "$NDK_URL" android-ndk-r28-linux.zip "$NDK_SHA256"
echo "NDK sha1 (Google-published): $(sha1sum "$DL/android-ndk-r28-linux.zip" | awk '{print $1}')  want $NDK_SHA1"
fetch "$BUN_ANDROID_URL" "$BUN_ANDROID_ZIP" "$BUN_ANDROID_SHA256"
fetch "$PYTHON_ANDROID_URL" "python-${PYTHON_VERSION}-aarch64-linux-android.tar.gz" "$PYTHON_ANDROID_SHA256"
fetch "$GIT_URL" "git-${GIT_VERSION}.tar.gz" "$GIT_SHA256"
fetch "$CURL_URL" "curl-${CURL_VERSION}.tar.xz" "$CURL_SHA256"
fetch "$OPENSSL_URL" "openssl-${OPENSSL_VERSION}.tar.gz" "$OPENSSL_SHA256"
fetch "$ZLIB_URL" "zlib-${ZLIB_VERSION}.tar.gz" "$ZLIB_SHA256"
fetch "$PCRE2_URL" "pcre2-${PCRE2_VERSION}.tar.gz" "$PCRE2_SHA256"
fetch "$EXPAT_URL" "expat-${EXPAT_VERSION}.tar.xz" "$EXPAT_SHA256"
fetch "$TOYBOX_URL" "toybox-${TOYBOX_VERSION}.tar.gz" "$TOYBOX_SHA256"
fetch "$BASH_URL" "bash-${BASH_VERSION}.tar.gz" "$BASH_SHA256"
fetch "$RIPGREP_URL" "ripgrep-${RIPGREP_VERSION}.tar.gz" "$RIPGREP_SHA256"
fetch "$CA_BUNDLE_URL" cacert.pem "$CA_BUNDLE_SHA256"
fetch "$NPM_URL" "npm-$NPM_VERSION.tgz" "$NPM_SHA256"
[ -d "$DL/npm" ] || { mkdir -p "$DL/npm" && tar xzf "$DL/npm-$NPM_VERSION.tgz" -C "$DL/npm" --strip-components=1; }
if [ ! -d "$DL"/android-ndk-r28 ]; then
  (cd "$DL" && unzip -q android-ndk-r28-linux.zip)
fi
echo "NDK ready: $DL/android-ndk-r28"
