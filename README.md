<div align="center">

# OpenCode SHΞN™

**OpenCode for Android 11 and newer — the full app, without the
"Your device isn't compatible with this version" wall.**

[![Latest release](https://img.shields.io/github/v/release/shervinofpersia/opencode-mobile?include_prereleases&sort=semver&label=release)](https://github.com/shervinofpersia/opencode-mobile/releases)
[![Android 11+](https://img.shields.io/badge/Android-11%2B%20(API%2030)-3DDC84?logo=android&logoColor=white)](#compatibility)
[![License: MIT](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE)
[![Upstream](https://img.shields.io/badge/upstream-anomalyco%2Fopencode--mobile-black?logo=github)](https://github.com/anomalyco/opencode-mobile)

[**⬇ Download the APK**](https://github.com/shervinofpersia/opencode-mobile/releases) ·
[Install](#install) ·
[Compatibility](#compatibility) ·
[What's different](#whats-different-from-upstream) ·
[Build notes](SHEN_BUILD.md)

</div>

---

OpenCode SHΞN™ is a community fork of
[anomalyco/opencode-mobile](https://github.com/anomalyco/opencode-mobile) that
lowers the minimum Android version from 13 to **Android 11 (API 30)** while
keeping upstream's features, icons and interface intact. It installs
**side-by-side** with the official app, so you can try it without replacing
anything.

> **فارسی:** نسخهٔ رسمی OpenCode روی اندرویدهای پایین‌تر از ۱۳ نصب نمی‌شود.
> این فورک همان اپ را با حفظ همهٔ فیچرها تا اندروید ۱۱ پایین آورده و کنار
> نسخهٔ اصلی نصب می‌شود. برای دانلود، از بخش
> [Releases](https://github.com/shervinofpersia/opencode-mobile/releases)
> آخرین نسخهٔ `shen-v*` را بگیرید.

## Install

1. Open [Releases](https://github.com/shervinofpersia/opencode-mobile/releases)
   and download the universal APK from the newest `shen-v*` release
   (for example `OpenCode-SHEN-0.9.18-shen.1-universal.apk`, ≈70 MB).
2. Open the downloaded file. If Android asks, allow installs from your
   browser (**Settings → Allow from this source**), then tap **Install**.
3. Open **OpenCode SHΞN** and pair it with your computer: run
   `opencode pair --remote` there, or type `/pair` in OpenCode and scan the
   code. **Enter a Server Manually** works too.

To update, install a newer `shen-v*` APK over the existing one — releases are
signed with a fixed key, so in-place updates keep your data.

The APK is larger than upstream's because it is a **universal** build (all CPU
architectures in one file) and carries compatibility fallbacks for older
Android versions.

## Compatibility

| Android | API | Behaviour |
| --- | --- | --- |
| 13 and newer | 33+ | Full upstream behaviour, including AGSL shaders, predictive back and per-app language |
| 12 / 12L | 31–32 | Dynamic Material You colours and newer platform features are guarded, with legacy equivalents where supported |
| 11 | 30 | Canvas fallbacks instead of AGSL `RuntimeShader` effects, `OnBackPressedDispatcher` instead of `OnBackInvoked`, and no runtime notification permission (the system notification switch is still respected) |

## What's different from upstream

Only what Android 11 support requires — nothing else:

- **Minimum version:** Android 11 / API 30 (upstream: Android 13).
- **Side-by-side package:** `ai.opencode.mobilecode.shen`, labelled
  *OpenCode SHΞN*, so it coexists with the official app.
- **Guarded platform APIs:** every API 31–33 call is version-checked, with a
  working fallback on older releases instead of a crash or a missing feature.
- **Universal signed APK releases**, published from GitHub Actions with a
  `SHA256SUMS.txt` checksum file.
- **Upstream tracking:** a daily workflow watches for new upstream
  `android/v*` releases and opens an issue here when one appears, so this
  fork is rebased and re-released in step with upstream.

Everything else — features, interface, icons and server contract — is
upstream OpenCode, unchanged.

## Known limitations

- **Push notifications** are registered against upstream's Firebase project
  and package, so they may not arrive on this side-by-side build without a
  dedicated Firebase app.
- **Per-app language** switching needs Android 13+; below that, the picker is
  browse-only.
- **Verified App Links** belong to the official package and may show a
  chooser; the `opencode://` scheme still opens this app directly.

## Repository layout

This is a fork of a monorepo, so upstream's other projects are still here.
The SHΞN build only ships the Android app.

| Folder | What it is |
| --- | --- |
| [`android/`](android/) | OpenCode for Android — Kotlin, Jetpack Compose, Gradle. **This is what SHΞN builds.** |
| [`ios/`](ios/) | OpenCode for iOS (upstream, not built here) |
| [`relay/`](relay/) | Notification relay for APNs/FCM (upstream) |
| [`packages/voice-logs/`](packages/voice-logs/) | Developer voice-log sink (upstream) |

Maintainer notes on building, releasing and tracking upstream live in
[SHEN_BUILD.md](SHEN_BUILD.md).

## Issues and contributions

Found a bug on Android 11 or 12, or a feature that behaves differently from
upstream? [Open an issue](https://github.com/shervinofpersia/opencode-mobile/issues)
and include your Android version, device model and the SHΞN version
(Settings, at the bottom). Bugs that also happen in the official app belong
[upstream](https://github.com/anomalyco/opencode-mobile/issues).

## Credits and license

OpenCode is created by the [Anomaly](https://github.com/anomalyco) team; all
credit for the app itself is theirs. This fork is maintained by
[@shervinofpersia](https://github.com/shervinofpersia) and is not affiliated
with or endorsed by Anomaly.

Licensed under the [MIT License](LICENSE), same as upstream.

<div align="center">

**☬ Exclusive SHΞN™ made**

</div>
