# OpenCode Mobile

> ## OpenCode SHΞN™ — Android 11+ community fork
>
> This fork (`shervinofpersia/opencode-mobile`, branch `shen/android11`) keeps upstream OpenCode's
> icons, logo and features while lowering Android support to **Android 11 / API 30** for a
> side-by-side build (`ai.opencode.mobilecode.shen`) with universal APK releases.
> Branding: **SHΞN™ / @shervinofpersia**. Upstream source: [anomalyco/opencode-mobile](https://github.com/anomalyco/opencode-mobile).
> See [SHEN_BUILD.md](SHEN_BUILD.md) for compatibility notes, release steps and upstream tracking.

The OpenCode apps for iOS and Android, the notification relay, and the packages they share.

| Folder | What | Stack |
| --- | --- | --- |
| [ios/](ios/) | OpenCode for iOS | SwiftUI, TCA, Tuist-style `Project.swift` |
| [android/](android/) | OpenCode for Android | Kotlin, Jetpack Compose, Gradle |
| [relay/](relay/) | Notify relay: completion callbacks to APNs and FCM | Cloudflare Worker, Bun |
| [packages/voice-logs/](packages/voice-logs/) | Developer voice log sink | TypeScript, Worker |

## Branches and releases

Every change merges to `dev`. Each project ships on its own, from the workflows in
`.github/workflows`: the apps release from `dev` and are tagged `ios/v*` and `android/v*`. The relay
deploys its dev stage from `dev`, and the live relay when `production` is fast-forwarded from `dev`.
