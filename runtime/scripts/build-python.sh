#!/usr/bin/env bash
# Python 3.14.11 from the official python.org Android embeddable package
# (PEP 738 tier-3; python-build-standalone has no Android build, Chaquopy
# would tie us to its Gradle plugin + pip index, Termux python is built for
# the com.termux prefix -- this is the cleanest source).
#
# Layout produced:
#   jniLibs/libpython3.14.so, libssl_python.so, libcrypto_python.so,
#           libsqlite3_python.so   (real shared libs, SONAMEs as shipped)
#   jniLibs/libpythonbin.so        (our Py_BytesMain PIE, RUNPATH $ORIGIN)
#   stage/python/lib/python3.14/   (trimmed stdlib incl. lib-dynload,
#                                   ensurepip's bundled pip wheel)
# Extension modules stay in extracted data and are dlopen()ed by CPython.
# That MUST be device-verified at targetSdk 37 (see REPORT.md B3); fallback
# is renaming each module to libpy_<name>.so in jniLibs + an import hook.
set -euo pipefail
source "$(dirname "$0")/common.sh"
PY_SRC="$SRC/python-android/prefix"
[ -d "$PY_SRC" ] || { mkdir -p "$SRC/python-android"
  tar xzf "$DL/python-$PYTHON_VERSION-aarch64-linux-android.tar.gz" -C "$SRC/python-android"; }
STAGE="$ROOT/artifacts/stage"; mkdir -p "$STAGE/python/lib"

for lib in libpython3.14.so libssl_python.so libcrypto_python.so libsqlite3_python.so; do
  cp "$PY_SRC/lib/$lib" "$JNILIBS/$lib"
done
# _ssl/_hashlib link the *_python OpenSSL copies; check with verify.sh.

$CC $CFLAGS $LDFLAGS -I"$PY_SRC/include/python3.14" \
  -o "$JNILIBS/libpythonbin.so" "$SRC/launcher/python-main.c" \
  -L"$JNILIBS" -lpython3.14 -Wl,-rpath,'$ORIGIN' -Wl,--enable-new-dtags
$STRIP "$JNILIBS/libpythonbin.so" || true

rm -rf "$STAGE/python/lib/python3.14"
cp -r "$PY_SRC/lib/python3.14" "$STAGE/python/lib/python3.14"
cd "$STAGE/python/lib/python3.14"
# Trim what an agent runtime does not need (keeps pip/venv/ssl/sqlite/ctypes):
rm -rf test idlelib turtledemo tkinter lib2to3 __pycache__ \
       config-3.14-aarch64-linux-android
find . -name '__pycache__' -type d -prune -exec rm -rf {} +
rm -f lib-dynload/_test*.so lib-dynload/_ctypes_test*.so lib-dynload/_xxtestfuzz*.so \
      lib-dynload/_remote_debugging*.so
mkdir -p site-packages
# sitecustomize: workspace installs + CA bundle defaults.
cat > sitecustomize.py <<'PY'
import os, sys
# Agent-installed packages live in the workspace venv / PIP_TARGET; the host
# sets PYTHONPATH accordingly. Nothing else is forced here.
_ca = os.environ.get("SSL_CERT_FILE")
if _ca and os.path.exists(_ca):
    os.environ.setdefault("REQUESTS_CA_BUNDLE", _ca)
PY
du -sh "$STAGE/python" "$JNILIBS"/libpython*
