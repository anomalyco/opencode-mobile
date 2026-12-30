#!/usr/bin/env bash
# Assemble assets/shen-runtime.zip + manifest from artifacts/stage.
# Data only -- no ELF executables (they live in jniLibs). Python lib-dynload
# .so files are dlopen()ed libraries, not executables; see REPORT.md B3.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"; source "$ROOT/VERSIONS.env"
STAGE="$ROOT/artifacts/stage"; ASSETS="$ROOT/artifacts/assets"
mkdir -p "$ASSETS" "$STAGE/etc"
for required in "$STAGE/python/lib/python3.14" "$STAGE/etc/cacert.pem" "$STAGE/share/git-core/templates"; do
  [ -e "$required" ] || { echo "package: missing $required (run build-native.sh + build-python.sh first)" >&2; exit 1; }
done
cat > "$STAGE/etc/profile" <<'EOF'
# SHΞN shell profile (sourced by bash login shells)
export EDITOR="${EDITOR:-vi}"
alias ll='ls -la'
PS1='shen:\w\$ '
EOF
# npm JS bundle if fetched by CI (optional; bun install works without it)
if [ -d "$ROOT/downloads/npm" ]; then
  rm -rf "$STAGE/npm"; cp -r "$ROOT/downloads/npm" "$STAGE/npm"
fi
rm -f "$ASSETS/shen-runtime.zip"
find "$STAGE" -exec touch -h -t 202601010000 {} + 2>/dev/null || true
(cd "$STAGE" && zip -qr -9 -X "$ASSETS/shen-runtime.zip" . -x 'git-root/*')
SHA="$(sha256sum "$ASSETS/shen-runtime.zip" | awk '{print $1}')"
cat > "$ASSETS/shen-runtime.json" <<EOF
{"version":"$OPENCODE_VERSION+$BUN_VERSION","sha256":"$SHA",
 "opencode":"$OPENCODE_VERSION","bun":"$BUN_VERSION","python":"$PYTHON_VERSION",
 "git":"$GIT_VERSION","bash":"$BASH_VERSION","toybox":"$TOYBOX_VERSION"}
EOF
ls -lh "$ASSETS"; cat "$ASSETS/shen-runtime.json"
# SHA256SUMS for every artifact the coordinator integrates
(cd "$ROOT/artifacts" && find jniLibs assets -type f -exec sha256sum {} + | sort -k2) \
  > "$ROOT/artifacts/SHA256SUMS"
cat "$ROOT/artifacts/SHA256SUMS"
