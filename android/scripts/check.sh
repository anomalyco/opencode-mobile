#!/usr/bin/env bash
# The one check: translations, then assemble every module, Android lint, and JVM unit tests.
#   scripts/check.sh            # everything
#   scripts/check.sh :feature:composer   # one module (+ what it depends on)
set -euo pipefail
cd "$(dirname "$0")/.."
python3 scripts/translations.py all
# macOS defaults to Homebrew's JDK 17; elsewhere Gradle runs on the `java` on PATH and
# provisions the JDK 17 toolchain itself.
if [[ "$(uname -s)" == Darwin ]]; then
  export JAVA_HOME="${JAVA_HOME:-/opt/homebrew/opt/openjdk@17}"
fi
if [[ $# -gt 0 ]]; then
  tasks=()
  for module in "$@"; do
    if [[ "$module" == ":app" ]]; then
      # SHΞN: :app has full/universal flavors, so its variants are named per flavor.
      tasks+=(":app:assembleFullDebug" ":app:assembleUniversalDebug"
              ":app:lintFullDebug" ":app:lintUniversalDebug"
              ":app:testFullDebugUnitTest" ":app:testUniversalDebugUnitTest")
    else
      tasks+=("$module:assembleDebug" "$module:lintDebug" "$module:testDebugUnitTest")
    fi
  done
  exec ./gradlew "${tasks[@]}"
fi
exec ./gradlew assembleDebug lintDebug testDebugUnitTest \
  :app:lintFullDebug :app:lintUniversalDebug \
  :app:testFullDebugUnitTest :app:testUniversalDebugUnitTest
