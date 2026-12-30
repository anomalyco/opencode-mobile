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
| Output | Signed universal APK (all ABIs) + `SHA256SUMS.txt` |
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

- **Push to `shen/android11`** — builds and verifies a signed universal APK
  as a workflow artifact. No release is published. Documentation-only pushes
  (`**.md`, `docs/**`) are skipped by `paths-ignore`, and any commit can skip
  CI entirely with `[skip ci]` in its message.
- **Tag `shen-v<major>.<minor>.<patch>.<rev>`** (e.g. `shen-v0.9.18.1`) —
  builds, verifies and publishes a GitHub Release with the universal APK and
  `SHA256SUMS.txt`. The version name becomes `<major>.<minor>.<patch>-shen.<rev>`
  (`0.9.18-shen.1`) and the version code is
  `major*1000000 + minor*10000 + patch*100 + rev`.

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
