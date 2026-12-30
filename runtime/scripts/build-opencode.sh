#!/usr/bin/env bash
# Build libopencode.so + libbun.so for arm64-v8a.
# Pinned: anomalyco/opencode v2.7.0, Bun 1.4.4 (upstream packageManager field
# is exactly bun@1.4.4 -- another reason to pin this pair together).
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"; source "$ROOT/VERSIONS.env"
JNILIBS="$ROOT/artifacts/jniLibs/arm64-v8a"; mkdir -p "$JNILIBS"
command -v bun >/dev/null && [ "$(bun --version)" = "$BUN_VERSION" ] || {
  echo "need bun $BUN_VERSION on PATH (have: $(bun --version 2>/dev/null || echo none))" >&2; exit 1; }

# 1. Bare Bun Android runtime -> libbun.so (agent runs JS/TS, bun install).
#    Kept separate from libopencode.so for phase 1 even though a compiled
#    Bun binary can act as the Bun CLI with BUN_BE_BUN=1 (verified on host):
#    isolation from OPENCODE_* env/defines and worker paths is worth the
#    ~49 MB compressed until BUN_BE_BUN is device-tested (see REPORT.md).
if [ ! -f "$JNILIBS/libbun.so" ]; then
  (cd "$ROOT/downloads" && unzip -oq "$BUN_ANDROID_ZIP")
  cp "$ROOT/downloads/bun-linux-aarch64-android/bun" "$JNILIBS/libbun.so"
  chmod +x "$JNILIBS/libbun.so"
fi

# 2. OpenCode server, headless (the Android app is the UI; no web bundle).
SRC="$ROOT/src/opencode-v$OPENCODE_VERSION"
[ -d "$SRC" ] || git clone --depth 1 --branch "$OPENCODE_TAG" "$OPENCODE_REPO" "$SRC"
cd "$SRC"
if git apply --check "$ROOT/patches/opencode-android.patch" 2>/dev/null; then
  git apply "$ROOT/patches/opencode-android.patch"
elif git apply --reverse --check "$ROOT/patches/opencode-android.patch" 2>/dev/null; then
  echo "Android patch already applied"
else
  echo "Android patch does not apply to opencode $OPENCODE_VERSION; rebase patches/opencode-android.patch" >&2
  exit 1
fi
# No lifecycle scripts: native postinstalls (node-pty etc.) are for other
# platforms and must not run / fail the Android build.
bun install --ignore-scripts
cd packages/cli
# OPENCODE_VERSION/CHANNEL are build-time defines (packages/script) AND are
# also set at runtime by the host: free models are rejected if the server
# reports a dev/local channel. --skip-ripgrep: we ship our own librg.so.
OPENCODE_VERSION="$OPENCODE_VERSION" OPENCODE_CHANNEL=latest \
OPENCODE_TARGET=linux-arm64-android \
  bun run script/build.ts --skip-web-ui --skip-ripgrep --skip-install
test -f dist/cli-linux-arm64-android/bin/opencode
cp dist/cli-linux-arm64-android/bin/opencode "$JNILIBS/libopencode.so"
chmod +x "$JNILIBS/libopencode.so"
ls -lh "$JNILIBS/libopencode.so" "$JNILIBS/libbun.so"
sha256sum "$JNILIBS/libopencode.so" "$JNILIBS/libbun.so"
