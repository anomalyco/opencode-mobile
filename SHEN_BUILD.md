# OpenCode SHΞN™ — Android 11+ fork

**Brand:** SHΞN™ · **Maintainer:** [@shervinofpersia](https://github.com/shervinofpersia)
**Upstream:** [anomalyco/opencode-mobile](https://github.com/anomalyco/opencode-mobile) · base `android/v0.9.18`

This fork builds the official OpenCode Android app with **minSdk 30 (Android 11)** and a separate
application ID so it installs beside the Play Store version:

| | |
|---|---|
| Application ID | `ai.opencode.mobilecode.shen` |
| Min SDK | 30 (Android 11) |
| Target / compile SDK | 37 / 37.1 |
| Output | Signed **universal** APK (all ABIs) |
| Icon / logo | Original upstream artwork |
| App label | `OpenCode SHΞN` |

## Compatibility

- **API 33+**: full upstream behaviour, including AGSL shaders, predictive back and per-app language.
- **API 31–32**: dynamic Material You colours, PiP builder flags, FGS notification behaviour and
  communication-device routing are guarded; legacy equivalents are used where the Android version
  supports them.
- **API 30**: AGSL `RuntimeShader` effects use Canvas fallbacks; `OnBackInvoked` uses
  `OnBackPressedDispatcher`; receiver flags use `ContextCompat.registerReceiver`; notification
  runtime permission is skipped (the system notification switch is still respected).

## Build and release (GitHub Actions only)

Secrets are fixed once and never rotated:

- `KEYSTORE_BASE64`, `KEYSTORE_PASSWORD`, `KEY_ALIAS`, `KEY_PASSWORD`
- Variables: `APP_ID`, `SIGNING_CERT_SHA256`

Workflow `.github/workflows/shen-build-release.yml`:

1. Push to `shen/android11` builds and verifies a signed APK as an artifact (no release).
2. Push a tag `shen-v<major>.<minor>.<patch>.<rev>` (for example `shen-v0.9.18.1`) to build,
   verify, and publish a GitHub Release with the universal APK and `SHA256SUMS.txt`.
   Version name becomes `0.9.18-shen.1`; version code is `major*1000000 + minor*10000 + patch*100 + rev`.

## Upstream upgrades

`.github/workflows/shen-upstream-watch.yml` runs daily, checks the latest upstream `android/v*`
release, and opens an issue when it is newer than `.github/upstream-release.txt`. To upgrade:
rebase/merge `shen/android11` onto the new upstream tag, fix any new API 31–33 references, update
`.github/upstream-release.txt`, then tag the next `shen-v...` release.

## Signing key backup

The release keystore backup and credentials are kept only on the maintainer's device under
`~/shen-keys/opencode-shen/` and in GitHub Actions secrets. **Never rotate the key** — Android only
allows in-place updates with the same signing key.

## Known limitations

- FCM push notifications are registered against upstream's Firebase project/package and may not
  arrive on the side-by-side package without a dedicated Firebase app.
- Per-app language switching requires Android 13+; below 13 the picker is browse-only.
- App Links verified for `ai.opencode.mobilecode` may show a chooser; the `opencode://` scheme still
  opens the app.
