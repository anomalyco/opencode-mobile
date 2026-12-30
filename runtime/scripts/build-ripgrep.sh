#!/usr/bin/env bash
# ripgrep for aarch64-linux-android (PIE, 16 KB aligned). Split out because
# it needs Rust; build-native.sh calls the same logic when cargo is present.
set -euo pipefail
source "$(dirname "$0")/common.sh"
export PATH="$ROOT/downloads/cargo/bin:$PATH"
[ -d "$SRC/ripgrep-$RIPGREP_VERSION" ] || tar -C "$SRC" -xf "$DL/ripgrep-$RIPGREP_VERSION.tar.gz"
cd "$SRC/ripgrep-$RIPGREP_VERSION"
mkdir -p .cargo
cat > .cargo/config.toml <<EOF
[target.aarch64-linux-android]
linker = "$TOOLCHAIN/bin/aarch64-linux-android${API}-clang"
ar = "$TOOLCHAIN/bin/llvm-ar"
rustflags = ["-C", "link-arg=-Wl,-z,max-page-size=16384", "-C", "link-arg=-Wl,-z,common-page-size=16384"]
EOF
# pcre2 feature needs a cross libpcre2; the default regex engine is enough
# for opencode search and keeps the binary self-contained.
cargo build --release --target aarch64-linux-android
cp target/aarch64-linux-android/release/rg "$JNILIBS/librg.so"
$STRIP "$JNILIBS/librg.so" || true
ls -lh "$JNILIBS/librg.so"
