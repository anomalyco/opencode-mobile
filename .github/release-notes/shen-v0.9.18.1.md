# OpenCode SHΞN™ 0.9.18-shen.1 — Android 11+ universal

Community build by **SHΞN™ / [@shervinofpersia](https://github.com/shervinofpersia)**, forked from official `anomalyco/opencode-mobile` **`android/v0.9.18`**.

## What is different
- **Runs on Android 11+ (API 30)** — Android 11, 12, 12L and newer. Upstream requires Android 13.
- **Side-by-side package** `ai.opencode.mobilecode.shen` — installs next to the Play Store OpenCode app without removing it.
- **Universal APK** — contains arm64-v8a, armeabi-v7a, x86 and x86_64 native libraries; no architecture split.
- **Original icon and logo** — app artwork and launcher icons are unchanged.
- **SHΞN™ branding** — app label is `OpenCode SHΞN`; Settings footer carries `SHΞN™ Edition · @shervinofpersia`.
- **Signed consistently** — every release uses the same release key; certificate SHA-256:
  `c8f0e37134c3eddd2f439b97df875b888be922a9ce60ea6e5434c6357fc612a8`

## Android 11–12 compatibility fallbacks
- AGSL `RuntimeShader` effects (activity orb, voice orb, dot scope, catch-up drift field, connection EKG, onboarding resonance field, message reveal glow) use lightweight Canvas fallbacks below Android 13.
- Predictive back and overlay back handlers use `OnBackPressedDispatcher` below Android 13.
- Material You dynamic colours fall back to the fixed System palette below Android 12.
- Haptics, voice audio routing, PiP flags, dictation FGS notification, and broadcast receiver flags use API-guarded legacy paths.
- Notification runtime permission prompt is skipped below Android 13 (system notification switch still applies).
- Per-app language switching uses the system `LocaleManager` on Android 13+; on Android 11–12 the picker lists languages but does not change the app locale.

## Notes
- FCM push registration is still tied to the upstream Firebase project/package. Push notifications may not work on this side-by-side package until its own Firebase app is registered; the app and local/server features work normally.
- Upstream changes are monitored by the daily `SHEN upstream Android release watch` workflow, which opens an issue when a new `android/v*` release appears.
- SHA-256 checksum for the APK is in `SHA256SUMS.txt`.
