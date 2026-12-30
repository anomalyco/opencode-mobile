#!/usr/bin/env bash
# Build the near-Termux toolchain for arm64-v8a / bionic / PIE / 16 KB pages.
# Outputs jniLibs lib*.so executables + extracted-data staging in artifacts/stage.
# Static-link OpenSSL/zlib/pcre2/expat into git+curl: no shared-lib sprawl,
# no SONAME collisions in nativeLibraryDir, each binary self-contained.
set -euo pipefail
source "$(dirname "$0")/common.sh"
PREFIX="$ROOT/artifacts/prefix"; STAGE="$ROOT/artifacts/stage"
mkdir -p "$PREFIX" "$STAGE/etc" "$STAGE/share/git-core/templates"
export PKG_CONFIG_PATH="$PREFIX/lib/pkgconfig"
export CPPFLAGS="-I$PREFIX/include" LDFLAGS="$LDFLAGS -L$PREFIX/lib"
JOBS="$(nproc)"
unpack() { # tarball dirname
  [ -d "$SRC/$2" ] || tar -C "$SRC" -xf "$DL/$1"
}

log "launcher (original MIT code)"
$CC $CFLAGS $LDFLAGS -o "$JNILIBS/libshen-launcher.so" "$SRC/launcher/shen-launcher.c"
$STRIP "$JNILIBS/libshen-launcher.so" || true

if [ ! -f "$PREFIX/lib/libz.a" ]; then
log "zlib $ZLIB_VERSION (static)"
unpack "zlib-$ZLIB_VERSION.tar.gz" "zlib-$ZLIB_VERSION"
(cd "$SRC/zlib-$ZLIB_VERSION" && CHOST="$HOST_TRIPLE" ./configure --prefix="$PREFIX" --static >/dev/null \
  && make -j"$JOBS" >/dev/null && make install >/dev/null)

fi
if [ ! -f "$PREFIX/lib/libssl.a" ]; then
log "openssl $OPENSSL_VERSION (static, no-shared)"
unpack "openssl-$OPENSSL_VERSION.tar.gz" "openssl-$OPENSSL_VERSION"
(cd "$SRC/openssl-$OPENSSL_VERSION" && \
  ANDROID_NDK_HOME="$ANDROID_NDK_HOME" ANDROID_NDK_ROOT="$ANDROID_NDK_HOME" PATH="$TOOLCHAIN/bin:$PATH" \
  ./Configure android-arm64 -D__ANDROID_API__="$API" no-shared no-tests \
    --prefix="$PREFIX" --openssldir="$STAGE/etc/ssl" >/dev/null && \
  make -j"$JOBS" build_libs >/dev/null && make install_dev >/dev/null)

fi
if [ ! -f "$PREFIX/lib/libpcre2-8.a" ]; then
log "pcre2 $PCRE2_VERSION (static, git grep -P)"
unpack "pcre2-$PCRE2_VERSION.tar.gz" "pcre2-$PCRE2_VERSION"
(cd "$SRC/pcre2-$PCRE2_VERSION" && ./configure --host="$HOST_TRIPLE" --prefix="$PREFIX" \
  --disable-shared --enable-static --enable-jit=no >/dev/null \
  && make -j"$JOBS" >/dev/null && make install >/dev/null)

fi
if [ ! -f "$PREFIX/lib/libexpat.a" ]; then
log "expat $EXPAT_VERSION (static, git http)"
unpack "expat-$EXPAT_VERSION.tar.xz" "expat-$EXPAT_VERSION"
(cd "$SRC/expat-$EXPAT_VERSION" && ./configure --host="$HOST_TRIPLE" --prefix="$PREFIX" \
  --disable-shared --enable-static --without-docbook >/dev/null \
  && make -j"$JOBS" >/dev/null && make install >/dev/null)

fi
if [ ! -f "$PREFIX/lib/libcurl.a" ]; then
log "curl $CURL_VERSION (binary only, static openssl/zlib)"
unpack "curl-$CURL_VERSION.tar.xz" "curl-$CURL_VERSION"
(cd "$SRC/curl-$CURL_VERSION" && ./configure --host="$HOST_TRIPLE" --prefix="$PREFIX" \
  --with-openssl="$PREFIX" --with-zlib="$PREFIX" --disable-shared --enable-static \
  --disable-ldap --disable-ldaps --without-libpsl --without-libidn2 --without-nghttp2 \
  --without-brotli --without-zstd --with-ca-bundle=/nonexistent/cacert.pem >/dev/null \
  && make -j"$JOBS" >/dev/null && make install >/dev/null)
# Executable must not be named libcurl.so (SONAME collision); symlink is "curl".
cp "$PREFIX/bin/curl" "$JNILIBS/libcurlbin.so"; $STRIP "$JNILIBS/libcurlbin.so" || true

fi
log "git $GIT_VERSION (GPL-2.0, separate binaries; see THIRD_PARTY_NOTICES.md)"
unpack "git-$GIT_VERSION.tar.gz" "git-$GIT_VERSION"
(cd "$SRC/git-$GIT_VERSION" && patch -p1 --forward < "$ROOT/patches/git-android.patch" >/dev/null 2>&1 || true)
# Bionic gaps git's configure cannot probe when cross-compiling:
cat > "$SRC/git-config.cache" <<'EOF'
ac_cv_fread_reads_directories=yes
ac_cv_snprintf_returns_bogus=no
ac_cv_c_c99_format=yes
EOF
(cd "$SRC/git-$GIT_VERSION" && \
  ./configure --host="$HOST_TRIPLE" --prefix=/usr --cache-file="$SRC/git-config.cache" \
    --with-openssl="$PREFIX" --with-zlib="$PREFIX" --with-expat="$PREFIX" \
    --with-libpcre2="$PREFIX" --with-curl="$PREFIX" \
    --without-tcltk --with-perl=/usr/bin/perl --with-python=/usr/bin/python3 --without-iconv \
    CFLAGS="$CFLAGS" LDFLAGS="$LDFLAGS" LIBS="-lssl -lcrypto -lz -ldl" >/dev/null && \
  make -j"$JOBS" NO_RUST=1 NO_GETTEXT=1 NO_PERL=1 NO_PYTHON=1 NO_TCLTK=1 \
    NO_INSTALL_HARDLINKS=1 INSTALL_SYMLINKS=1 \
    GIT_EXEC_PATH=/usr/libexec/git-core CURL_CONFIG="$PREFIX/bin/curl-config" >/dev/null && \
  make install DESTDIR="$STAGE/git-root" NO_RUST=1 NO_GETTEXT=1 NO_PERL=1 NO_PYTHON=1 NO_TCLTK=1 \
    NO_INSTALL_HARDLINKS=1 CURL_CONFIG="$PREFIX/bin/curl-config" >/dev/null)
# Only the executables go to jniLibs; templates/data are extracted at first run.
# GIT_EXEC_PATH + GIT_TEMPLATE_DIR are set by the host to the symlink farm /
# extracted data, so the compiled-in /usr prefix is never used at runtime.
cp "$STAGE/git-root/usr/bin/git" "$JNILIBS/libgit.so"
cp "$STAGE/git-root/usr/libexec/git-core/git-remote-http" "$JNILIBS/libgit-remote-http.so"
$STRIP "$JNILIBS/libgit.so" "$JNILIBS/libgit-remote-http.so" || true
cp -r "$STAGE/git-root/usr/share/git-core/templates/." "$STAGE/share/git-core/templates/" 2>/dev/null || true

log "toybox $TOYBOX_VERSION (0BSD multicall: ls/cp/mv/grep/sed/awk/find/tar/...)"
unpack "toybox-$TOYBOX_VERSION.tar.gz" "toybox-$TOYBOX_VERSION"
(cd "$SRC/toybox-$TOYBOX_VERSION" && make distclean >/dev/null 2>&1 || true
  # defconfig + the shell: toysh is still pending upstream, we ship bash for
  # the interactive/agent shell and toybox for the coreutils surface.
  make defconfig >/dev/null
  # bionic has no crypt()/shadow passwords: su/login cannot build or work
  sed -i 's/^CONFIG_SU=y/# CONFIG_SU is not set/; s/^CONFIG_LOGIN=y/# CONFIG_LOGIN is not set/' .config
  # CROSS_COMPILE prefix trick documented by toybox for the NDK:
  ln -sf "$TOOLCHAIN/bin/aarch64-linux-android${API}-clang" "$TOOLCHAIN/bin/aarch64-linux-android-cc" 2>/dev/null || true
  env -u CC -u CXX make -j"$JOBS" CROSS_COMPILE=aarch64-linux-android- \
    CFLAGS="$CFLAGS" LDFLAGS="$LDFLAGS" LIBS="-lssl -lcrypto -lz -ldl" >/dev/null)
cp "$SRC/toybox-$TOYBOX_VERSION/toybox" "$JNILIBS/libtoybox.so"
$STRIP "$JNILIBS/libtoybox.so" || true

log "bash $BASH_VERSION (GPL-3.0, separate binary)"
unpack "bash-$BASH_VERSION.tar.gz" "bash-$BASH_VERSION"
(cd "$SRC/bash-$BASH_VERSION" && \
  ./configure --host="$HOST_TRIPLE" --prefix=/usr --without-bash-malloc \
    --disable-nls --enable-static-link=no \
    bash_cv_job_control_missing=present bash_cv_sys_named_pipes=present \
    bash_cv_getcwd_malloc=yes bash_cv_func_sigsetjmp=present \
    ac_cv_func_mmap_fixed_mapped=yes >/dev/null && \
  make -j"$JOBS" >/dev/null)
cp "$SRC/bash-$BASH_VERSION/bash" "$JNILIBS/libbash.so"
$STRIP "$JNILIBS/libbash.so" || true

log "ripgrep $RIPGREP_VERSION (MIT/Unlicense, Rust aarch64-linux-android)"
if command -v cargo >/dev/null; then
  unpack "ripgrep-$RIPGREP_VERSION.tar.gz" "ripgrep-$RIPGREP_VERSION"
  rustup target add aarch64-linux-android >/dev/null 2>&1 || true
  mkdir -p "$SRC/ripgrep-$RIPGREP_VERSION/.cargo"
  cat > "$SRC/ripgrep-$RIPGREP_VERSION/.cargo/config.toml" <<EOF
[target.aarch64-linux-android]
linker = "$TOOLCHAIN/bin/aarch64-linux-android${API}-clang"
ar = "$TOOLCHAIN/bin/llvm-ar"
rustflags = ["-C", "link-arg=-Wl,-z,max-page-size=16384"]
EOF
  (cd "$SRC/ripgrep-$RIPGREP_VERSION" && cargo build --release --target aarch64-linux-android \
    --features pcre2 2>&1 | tail -3) || \
  (cd "$SRC/ripgrep-$RIPGREP_VERSION" && cargo build --release --target aarch64-linux-android 2>&1 | tail -3)
  cp "$SRC/ripgrep-$RIPGREP_VERSION/target/aarch64-linux-android/release/rg" "$JNILIBS/librg.so"
  $STRIP "$JNILIBS/librg.so" || true
else
  echo "SKIP ripgrep: no cargo on this host (CI installs Rust $RUST_VERSION; see ci/runtime.yml)"
fi

log "ca-certificates (Mozilla bundle via curl.se)"
cp "$DL/cacert.pem" "$STAGE/etc/cacert.pem"
ls -lh "$JNILIBS"
