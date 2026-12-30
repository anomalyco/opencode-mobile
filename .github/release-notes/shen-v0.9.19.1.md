<!--
  DRAFT release notes for shen-v0.9.19.1 — coordinator integrates.
  DO NOT PUBLISH until Shervin has tested on his HONOR 90 Lite.
  Fill every [PLACEHOLDER: ...], verify upstream items against the upstream
  android/v0.9.19 release notes, then remove this comment block.
-->

# OpenCode SHΞN™ shen-v0.9.19.1

Android 11+ (API 30) fork of upstream `android/v0.9.19` — now in **two
flavors**, and the Full flavor runs the OpenCode server **on the phone**.

**☬ Exclusive SHΞN™ made**

## Which file should I download?

|  | **Full** (embedded server) | **Universal** (client only) |
| --- | --- | --- |
| File | `OpenCode-SHEN-0.9.19-shen.1-full-arm64-v8a.apk` | `OpenCode-SHEN-0.9.19-shen.1-universal.apk` |
| Size | <!-- [PLACEHOLDER: final size; expected ~150–175 MB larger than Universal] --> | <!-- [PLACEHOLDER: final size; previous universal ≈74 MB] --> |
| CPU | arm64-v8a only (64-bit ARM) | All ABIs, incl. armeabi-v7a and x86 / x86_64 |
| Server | Built in — auto-connects locally on `127.0.0.1`, no Termux/PC needed | External server only (PC or Termux), as before |
| External server | ✅ Still fully supported — switch local ⇄ external | ✅ Supported, as before |

Not sure about your CPU? Check **Supported ABIs** in a device-info app
(e.g. CPU-Z), or run `adb shell getprop ro.product.cpu.abilist`. If
`arm64-v8a` is listed, you can use Full; if you only see `armeabi-v7a`,
download Universal.

**Updating from shen-v0.9.18.1 (or any earlier `shen-v*`):** install either
flavor **over** the existing app — same package
(`ai.opencode.mobilecode.shen`), same signing key, higher version code. No
uninstall, and your data, saved external servers and pairing are kept.
Both flavors carry versionCode 91901, so switching flavor is never a downgrade. <!-- [PLACEHOLDER: flavor-switch + saved-pairing behaviour tested on-device] -->

> **External servers are not going anywhere.** In both flavors, connecting
> to OpenCode on your computer or in Termux works exactly as it did before.
> The embedded server in Full is an extra option: you choose whether a
> session runs on the local server or on one of your saved external servers.

## SHΞN changes in this release

- **Embedded OpenCode server (Full flavor).** The server runs inside the
  app and the client auto-connects to it on `127.0.0.1`. Open the app and
  start working — no Termux, no computer, nothing else to install.
- **Near-Termux runtime (Full flavor).** bash + toybox core tools, git 2.98
  with HTTPS, curl, ripgrep, Bun 1.4.4 / Node (npm included), and Python
  3.14 with pip. The agent can write and run its own Python/JavaScript and
  download/install packages (`bun install`, `npm install`, `pip install`).
  Workspace lives in app storage; shared storage is only used with your
  permission.
- **Two flavors, one app.** Full (arm64-v8a, embedded server) and Universal
  (all ABIs, client only) share the same package name and signing key, so
  either one updates an existing install in place.
- **Upstream sync to `android/v0.9.19`** (clean rebase of the SHΞN branch),
  with the usual SHΞN Android 11+ compatibility guards (API 31–33 calls
  version-checked with fallbacks).
- **Third-party notices** for the bundled runtime are in
  [`THIRD_PARTY_NOTICES.md`](https://github.com/shervinofpersia/opencode-mobile/blob/shen/android11/THIRD_PARTY_NOTICES.md)
  (also shipped in the Full APK assets); GPL corresponding source + build
  recipes are the public `runtime/` directory.

## Upstream highlights (android/v0.9.19)

<!-- [PLACEHOLDER: verify each item and its wording against the upstream android/v0.9.19 release notes / linked PRs before publishing] -->

- **#482** — Project picker: keyboard anchors fixed.
- **#483** — Slash commands now run on the selected model.
- **#484** — Android session list scrolling fixed.
- **#239** — Share-sheet dictation.
- **#248** — Folder browsing against Windows servers.
- **#249** — In-progress task items shown.
- **#257** — Connection failures now come with explanations.
- **#258** — Mermaid diagram repair.
- Voice and pairing fixes.

Full upstream details: https://github.com/anomalyco/opencode-mobile/releases/tag/android%2Fv0.9.19

## Known limitations

- **Embedded server is arm64-only.** Bun's Android builds are
  aarch64/x86_64 only (no 32-bit), so Full requires arm64-v8a. 32-bit and
  x86 devices: use Universal with an external server.
- **The runtime is not full Termux.** It runs as the app's UID (no root),
  has no full Termux `pkg` repository, **no Termux:API in phase 1**, and
  the in-app terminal has **degraded PTY support in phase 1** —
  interactive full-screen terminal programs may misbehave; ordinary
  commands run fine. <!-- [PLACEHOLDER: refine after on-device testing] -->
- **Full is a large download** (server + runtime bundled). Universal stays
  the small, client-only option.
- **Play Protect may warn** about the app. The signing certificate is new
  and has few installs, so it has little reputation history; the same key
  is kept across releases (that is what enables in-place updates) and the
  warning fades with distribution. Download only from this release and
  verify the checksums below. No bypass tricks are used.
- Push notifications are registered against upstream's Firebase
  project/package and may not arrive on this side-by-side build.
- Per-app language switching needs Android 13+; below that the picker is
  browse-only.
- Verified App Links belong to the official package and may show a
  chooser; the `opencode://` scheme still opens this app directly.
<!-- [PLACEHOLDER: add any further limitations found in HONOR 90 Lite testing] -->

## Checksums

Verify your download against `SHA256SUMS.txt` attached to this release.

```
[PLACEHOLDER: SHA-256 of Full APK]       OpenCode-SHEN-0.9.19-shen.1-full-arm64-v8a.apk
[PLACEHOLDER: SHA-256 of Universal APK]  OpenCode-SHEN-0.9.19-shen.1-universal.apk
```

Signing certificate SHA-256 fingerprint (same key as previous `shen-v*`
releases):

```
c8f0e37134c3eddd2f439b97df875b888be922a9ce60ea6e5434c6357fc612a8
```

CI verifies this fingerprint on both APKs before publishing.
<!-- [PLACEHOLDER: confirm fingerprint against both final signed APKs] -->

## فارسی (خلاصه)

این نسخه بر پایهٔ آپ‌استریم `0.9.19` است و دو طعم دارد: **Full** سرور
OpenCode را داخل اپ دارد و بدون Termux و کامپیوتر روی خود گوشی اجرا
می‌شود (فقط arm64-v8a، حجم بیشتر)؛ **Universal** سبک و برای همهٔ
معماری‌هاست و به سرور بیرونی وصل می‌شود. در هر دو نسخه اتصال به سرور
بیرونی (کامپیوتر یا Termux) دقیقاً مثل قبل کار می‌کند و خودتان انتخاب
می‌کنید. به‌روزرسانی روی نسخهٔ قبلی نصب می‌شود، بدون حذف اپ و با حفظ
سرورهای ذخیره‌شده.

**☬ Exclusive SHΞN™ made**
