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

It ships in **two flavors**. Both are the same app — same package
(`ai.opencode.mobilecode.shen`), same signing key, same interface — and **both
can connect to an external OpenCode server** (on your computer or in Termux on
the phone), exactly as before. The difference is whether the OpenCode server
itself is also built into the app:

|  | **Full** (embedded server) | **Universal** (client only) |
| --- | --- | --- |
| OpenCode server | **Built in.** Runs on the phone; the app auto-connects on `127.0.0.1`. No Termux and no computer needed to get started. | Not included. Connects to a server you run elsewhere. |
| External server (PC / Termux) | ✅ Supported, exactly as before — switch between "This phone" and your saved servers in the server menu | ✅ Supported, exactly as before |
| CPU architecture | **arm64-v8a only** (64-bit ARM) | All ABIs in one file, including armeabi-v7a (32-bit ARM) and x86 / x86_64 |
| Download size | Much larger (server + runtime bundled) | Smaller |
| Android version | Android 11+ (API 30) | Android 11+ (API 30) |
| Choose this if… | Your phone is 64-bit ARM and you want OpenCode to run entirely on the phone | Your device is 32-bit or x86, storage is tight, or you only ever connect to a server on your PC / in Termux |

Not sure about your CPU? Install a device-info app (for example CPU-Z) and look
for **Supported ABIs**: if `arm64-v8a` is listed, Full will run; if you only see
`armeabi-v7a`, download Universal. With ADB:
`adb shell getprop ro.product.cpu.abilist` prints the same list.

> **فارسی:** نسخهٔ رسمی OpenCode روی اندرویدهای پایین‌تر از ۱۳ نصب نمی‌شود؛
> این فورک همان اپ را با حفظ همهٔ فیچرها تا اندروید ۱۱ پایین آورده و کنار
> نسخهٔ اصلی نصب می‌شود.
>
> حالا دو نسخه داریم: **Full** سرور OpenCode را داخل خود اپ دارد و بدون
> Termux و بدون کامپیوتر، مستقیم روی گوشی اجرا می‌شود (فقط گوشی‌های
> ۶۴بیتی ARM ‏— arm64-v8a — و حجمش بیشتر است). **Universal** سبک‌تر است،
> روی همهٔ معماری‌ها (از جمله ۳۲بیتی) نصب می‌شود و مثل قبل به سرور
> بیرونی وصل می‌شود.
>
> مهم: در **هر دو** نسخه اتصال به سرور بیرونی (کامپیوتر یا Termux) دقیقاً
> مثل قبل کار می‌کند؛ سرور داخلی یک امکان اضافه است و خودتان انتخاب
> می‌کنید به کدام وصل شوید. به‌روزرسانی روی نسخهٔ قبلی نصب می‌شود و
> سرورهای ذخیره‌شده و جفت‌سازی‌تان حفظ می‌شود — نیازی به حذف اپ نیست.
>
> برای دانلود، از بخش
> [Releases](https://github.com/shervinofpersia/opencode-mobile/releases)
> آخرین نسخهٔ `shen-v*` را بگیرید.
>
> **☬ Exclusive SHΞN™ made**

## Install

1. Open [Releases](https://github.com/shervinofpersia/opencode-mobile/releases)
   and download an APK from the newest `shen-v*` release:
   - **Full** (`OpenCode-SHEN-…-full-arm64-v8a.apk`) — 64-bit ARM phones. Runs
     the OpenCode server **inside the app**: open it and start working, no
     Termux or computer needed. External servers still work too.
   - **Universal** (`OpenCode-SHEN-…-universal.apk`) — every CPU architecture,
     client only: connects to OpenCode in Termux or on a computer, as before.
2. Open the downloaded file. If Android asks, allow installs from your
   browser (**Settings → Allow from this source**), then tap **Install**.
3. Open **OpenCode SHΞN**. With Full it connects to the on-phone server by
   itself. To use an external server instead (either flavor), pair with your
   computer: run `opencode pair --remote` there, or type `/pair` in OpenCode
   and scan the code. **Enter a Server Manually** works too. Switch between
   "This phone" and your saved servers any time from the server menu.

To update, install a newer `shen-v*` APK over the existing one — both flavors
share the same package and fixed signing key, so in-place updates (including
switching flavor) keep your data, saved servers and pairing.

The Universal APK is larger than upstream's because it carries all CPU
architectures in one file plus compatibility fallbacks for older Android
versions; Full is larger again because it bundles the server runtime.

### About the Play Protect warning

Android may warn that the app is from an unknown developer, or that Play
Protect has not seen it before. This is expected for a small community
release: the warning is about the **reputation of the signing certificate**
— a new certificate with few installs has little history for Play Protect to
judge — not a finding that this app is harmful. SHΞN releases deliberately
keep the **same signing key** from release to release (that is what makes
in-place updates possible), so the certificate builds history over time and
the warning fades as more people install from the official releases. There
are no tricks to bypass Play Protect, and none are used here.

Before installing anyway, check that the file really is ours:

1. Download only from the official Releases page of this repository.
2. Verify the APK against the release's `SHA256SUMS.txt`
   (`sha256sum -c SHA256SUMS.txt` on a computer, or compare the hash your
   file manager shows).
3. The signing certificate SHA-256 fingerprint is
   `c8f0e37134c3eddd2f439b97df875b888be922a9ce60ea6e5434c6357fc612a8`
   — the same key as previous `shen-v*` releases.

If a checksum does not match, do not install the file.

## Embedded server (Full flavor) — and external servers still work

The Full flavor embeds the OpenCode server (2.7.0) in the app. On launch it
starts locally and the app auto-connects to it over `127.0.0.1`, so the whole
agent — sessions, tools, file edits, shell commands — runs on the phone.
Nothing else needs to be installed: no Termux, no PC, no account with us,
and no server in between.

**This is an option, not a replacement.** Both flavors keep external-server
connection exactly as it works today:

- Pair with OpenCode on your **computer** (`opencode pair --remote`, `/pair`,
  or manual entry), or with a server running in **Termux** on the phone.
- In the Full flavor you can **choose and switch** between "This phone" and
  your saved external servers from the server menu.
- Updating in place keeps your **saved external servers and pairing** —
  installing Full does not remove or reset them. The embedded server is never
  saved as an external server (its port and password are per-boot).

### What the embedded runtime can do

Full bundles a near-Termux runtime so the agent can actually work on the
phone, not just chat:

- **bash + toybox core tools** for everyday file and text work.
- **Git 2.98 with HTTPS** — clone, pull, commit and push over HTTPS.
- **curl** and **ripgrep** (`rg`) for fetching and fast code search.
- **Bun / Node** JavaScript runtime and **Python 3.14 with pip**.
- The agent can **write and run its own Python and JavaScript**, and can
  **download and install packages** (`bun install`, `npm install`,
  `pip install`) when a task needs them. Installs land in app storage.
- **Workspace in app storage** by default. Shared storage (your regular
  files) is only touched with your permission, through the app.

### Honest limits

The embedded runtime is close to Termux, but it is not Termux, and it is not
root:

- Everything runs as the **app's own UID** — no root, no access to other
  apps' private data, and Android's normal app sandbox rules apply.
- There is **no full Termux package repository** (`pkg`): the bundled tools
  plus Python/JS package installs cover most agent work, but arbitrary
  Termux packages cannot be installed. There is also no C/C++/Rust compiler,
  so Python sdists and native JS addons without an android-arm64 build fail.
- **No Termux:API in phase 1** — no direct access to phone hardware APIs
  (camera, sensors, SMS, etc.) through the agent.
- **No PTY in phase 1**: the shell tool runs non-interactive commands;
  interactive full-screen terminal programs may not behave correctly.
- The embedded server is **arm64-only**. Bun's Android builds are
  aarch64/x86_64 only — there is no 32-bit build — so 32-bit devices use
  the Universal flavor with an external server.
- While the embedded server runs, an ongoing notification with a Stop action
  is shown (foreground service). Long-running work is still subject to
  Android background limits and battery optimisation.

## Compatibility

| Android | API | Behaviour |
| --- | --- | --- |
| 13 and newer | 33+ | Full upstream behaviour, including AGSL shaders, predictive back and per-app language |
| 12 / 12L | 31–32 | Dynamic Material You colours and newer platform features are guarded, with legacy equivalents where supported |
| 11 | 30 | Canvas fallbacks instead of AGSL `RuntimeShader` effects, `OnBackPressedDispatcher` instead of `OnBackInvoked`, and no runtime notification permission (the system notification switch is still respected) |

## What's different from upstream

What Android 11 support requires, plus the embedded server:

- **Minimum version:** Android 11 / API 30 (upstream: Android 13).
- **Side-by-side package:** `ai.opencode.mobilecode.shen`, labelled
  *OpenCode SHΞN*, so it coexists with the official app.
- **Guarded platform APIs:** every API 31–33 call is version-checked, with a
  working fallback on older releases instead of a crash or a missing feature.
- **Full / Universal flavors** (above): Full embeds the OpenCode server and a
  near-Termux runtime (built in CI from the pinned recipes in
  [`runtime/`](runtime/); see [`RUNTIME_CONTRACT.md`](RUNTIME_CONTRACT.md)).
  External-server connection is preserved in both flavors.
- **Signed APK releases**, published from GitHub Actions with a
  `SHA256SUMS.txt` checksum file.
- **Upstream tracking:** a daily workflow watches for new upstream
  `android/v*` releases and opens an issue here when one appears, so this
  fork is rebased and re-released in step with upstream.

Everything else — features, interface, icons and the external-server
contract — is upstream OpenCode, unchanged.

## Known limitations

- **Embedded server is arm64-only** (Full flavor). 32-bit ARM and x86
  devices use the Universal flavor and connect to an external server.
- **No Termux:API and no PTY in phase 1** of the embedded runtime; no full
  Termux `pkg` repository. See [Honest limits](#honest-limits).
- **Full is a large download** because it bundles the server and runtime.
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
| [`runtime/`](runtime/) | SHΞN embedded-server runtime recipes (pinned sources, built in CI) |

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

The Full flavor additionally bundles third-party components. Full notices,
versions and source offers are in
[`THIRD_PARTY_NOTICES.md`](THIRD_PARTY_NOTICES.md). In summary:

| Component | Role | License |
| --- | --- | --- |
| OpenCode (upstream app + server 2.7.0) | The app and the embedded server | MIT |
| Bun 1.4.4 | JavaScript runtime for the embedded server and agent | MIT (bundled components under their own licenses) |
| Git 2.98.0 | Version control (separate binary) | GPL-2.0 — separate binary; corresponding source + recipe in [`runtime/`](runtime/) |
| bash 5.3 | Shell (separate binary) | GPL-3.0-or-later — separate binary; source + recipe in [`runtime/`](runtime/) |
| toybox 0.8.15 | Core tools | 0BSD |
| curl 8.24.0 | HTTP client | curl license |
| ripgrep 15.2.0 | Fast code search | MIT / Unlicense (dual) |
| Python 3.14.11 (+ pip) | Python runtime | PSF License |
| npm 12.2.3 (JS) | Package manager, run by Bun-as-node | Artistic-2.0 / MIT deps |

Prior community work on running OpenCode on Android under MIT licenses —
including projects by **hi77x**, **FXYT** and **BIDZZ-RAWR** — is gratefully
acknowledged; see `THIRD_PARTY_NOTICES.md` for the specific attributions. No
code from Yhoanes/opencode-android (BY-NC) is used.

<div align="center">

**☬ Exclusive SHΞN™ made**

</div>
