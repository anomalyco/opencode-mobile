# OpenCode SHΞN™ — build and release notes

Maintainer notes for the Android 11+ fork. For what the app is and how to
install it, see [README.md](README.md).

| | |
| --- | --- |
| Upstream | [anomalyco/opencode-mobile](https://github.com/anomalyco/opencode-mobile) |
| Branch | `shen/android11` (default branch of this fork) |
| Application ID | `ai.opencode.mobilecode.shen` |
| App label | `OpenCode SHΞN` |
| Min SDK | 30 (Android 11) |
| Target / compile SDK | 37 / 37.1 |
| Output | Signed Full APK (arm64-v8a, embedded server) + Universal APK (all ABIs, client only) + `SHA256SUMS.txt` |
| Tracked upstream release | [`.github/upstream-release.txt`](.github/upstream-release.txt) |

## Compatibility rules

Every platform API newer than API 30 must be version-guarded, with a working
fallback — never a crash and never a silently missing feature:

- **API 33+** — full upstream behaviour (AGSL shaders, predictive back,
  per-app language).
- **API 31–32** — guard dynamic Material You colours, PiP builder flags, FGS
  notification behaviour and communication-device routing.
- **API 30** — Canvas fallbacks for AGSL `RuntimeShader` effects,
  `OnBackPressedDispatcher` instead of `OnBackInvoked`,
  `ContextCompat.registerReceiver` for receiver flags, and no runtime
  notification permission.

## Build and release

Releases are built **only** by GitHub Actions
([`.github/workflows/shen-build-release.yml`](.github/workflows/shen-build-release.yml));
signing credentials live in Actions secrets and are never committed.

- **Push to `shen/android11`** — builds and verifies both signed APKs as
  workflow artifacts. No release is published. Documentation-only changes
  (`**.md`, `docs/**`) are `paths-ignore`d and never trigger a build.
- **Tag `shen-v<major>.<minor>.<patch>.<rev>`** (e.g. `shen-v0.9.19.1`) —
  builds, verifies and publishes a GitHub Release with both APKs and
  `SHA256SUMS.txt`. The version name becomes `<major>.<minor>.<patch>-shen.<rev>`
  (`0.9.19-shen.1`) and the version code is
  `major*1000000 + minor*10000 + patch*100 + rev` (`91901`), identical for both
  flavors so switching flavor is never a downgrade.
- **Artifact/CI builds** are named `<base>-shen.ci.<run>` with a version code
  strictly between the previous release and the next tag release
  (`91802..91900` for the 0.9.19 cycle: `91802 + run_number % 99`), so a CI
  build installs over the last release and the release installs over any CI
  build. The window holds 99 codes, so after 99 CI builds a newer artifact may
  need `adb install -d` over an older CI build; releases are never affected.
- **Flavors** (`android/app/build.gradle.kts`, dimension `distribution`):
  `full` (arm64-v8a, `useLegacyPackaging`, embedded server — see
  [`RUNTIME_CONTRACT.md`](RUNTIME_CONTRACT.md)) and `universal` (all ABIs,
  client only). Same `applicationId`, same signing config. CI verifies the
  signer fingerprint, package, version, minSdk and ABI set of **both** APKs,
  the complete runtime file set + assets in Full, and their absence in
  Universal; any missing runtime file fails the build, tag or not.
- **Embedded runtime** is built by the workflow's `runtime` job from the
  pinned recipes in [`runtime/`](runtime/) (OpenCode 2.7.0 server, Bun 1.4.4,
  git/bash/toybox/curl/ripgrep, CPython 3.14; every download SHA-256-verified)
  and placed into `android/app/src/full/{jniLibs,assets}` before Gradle runs.
  Runtime binaries are never committed. Downloads and the cargo registry are
  cached keyed on `runtime/VERSIONS.env`. ELF verification
  (`runtime/scripts/verify.sh`) is not a device test: server health, git/curl
  HTTPS, bun/npm/pip installs and the external-server switch must be
  smoke-tested on a real arm64 device before tagging a release.

The signing key is fixed and must never be rotated: Android only allows
in-place updates signed with the same key. Keep an offline backup of the
keystore and its credentials.

A manual full-lint gate is available as the **SHEN Android lint** workflow
(`workflow_dispatch`).

## Tracking upstream

[`.github/workflows/shen-upstream-watch.yml`](.github/workflows/shen-upstream-watch.yml)
runs daily, compares the latest upstream `android/v*` release against
`.github/upstream-release.txt`, and opens an issue when upstream is newer.

To upgrade:

1. Rebase or merge `shen/android11` onto the new upstream tag.
2. Audit new code for unguarded API 31–33 references and add fallbacks.
3. Update `.github/upstream-release.txt`.
4. Push, let the branch build verify, then tag the next `shen-v*` release.

## Known limitations

- FCM push notifications are registered against upstream's Firebase
  project/package and may not arrive on the side-by-side package without a
  dedicated Firebase app.
- Per-app language switching requires Android 13+; below 13 the picker is
  browse-only.
- App Links verified for `ai.opencode.mobilecode` may show a chooser; the
  `opencode://` scheme still opens the app.
