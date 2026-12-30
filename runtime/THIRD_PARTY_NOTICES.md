# Third-party notices — SHΞN Full-flavor runtime

OpenCode SHΞN™ is a fork of
[anomalyco/opencode-mobile](https://github.com/anomalyco/opencode-mobile),
licensed under the MIT License, same as upstream (see `LICENSE`). The
**Universal** flavor is client-only and bundles none of the components below.
The **Full** flavor additionally bundles them; this file ships in the Full APK
assets (`THIRD_PARTY_NOTICES.md`) and lives at the repository root and in
`runtime/`. Versions/hashes are pinned in `runtime/VERSIONS.env`; build
recipes are `runtime/scripts/build-*.sh`.

| component | version | license | source / recipe |
|---|---|---|---|
| OpenCode server | 2.7.0 | MIT © anomalyco | github.com/anomalyco/opencode tag `v2.7.0` + `runtime/patches/opencode-android.patch` |
| Android patch approach | — | MIT | hi77x/opencode-android `6e61a40` (docs/android/UPSTREAM_PATCHES.md), FXYT/OpenCodeAndroid, BIDZZ-RAWR/OPENCODE-ANDROID — ideas/patch set adapted with attribution; no Yhoanes/opencode-android code (BY-NC) used |
| Bun runtime | 1.4.4 | MIT (oven-sh/bun LICENSE.md; bundled JSC/WebKit LGPL/BSD notices in upstream) | official `bun-linux-aarch64-android.zip` release asset, SHA-256 pinned |
| CPython | 3.14.11 | PSF License | python.org Android embeddable package (aarch64), SHA-256 pinned |
| OpenSSL (in CPython + static in git/curl) | 3.5.10 / CPython's | Apache-2.0 | openssl.org / python.org package |
| SQLite (in CPython) | CPython's | public domain | python.org package |
| git | 2.98.0 | **GPL-2.0** (separate binary `libgit.so`, not linked into app code) | github.com/git/git tag `v2.98.0`; recipe `runtime/scripts/build-native.sh`; corresponding source = that tag + `runtime/patches/git-android.patch` + this recipe |
| bash | 5.3 | **GPL-3.0-or-later** (separate binary `libbash.so`) | ftp.gnu.org/gnu/bash; recipe `runtime/scripts/build-native.sh` |
| toybox | 0.8.15 | 0BSD | landley.net/toybox |
| curl | 8.24.0 | curl license (MIT/X derivate) | curl.se |
| ripgrep | 15.2.0 | MIT OR Unlicense | github.com/BurntSushi/ripgrep |
| zlib | 1.3.2 | zlib license | github.com/madler/zlib (static in git/curl) |
| PCRE2 | 10.50 | BSD-3-Clause | github.com/PCRE2Project/pcre2 (static in git) |
| Expat | 2.11.0 | MIT | github.com/libexpat/libexpat (static in git) |
| CA certificates | Mozilla bundle via curl.se | MPL-2.0 (data) | curl.se/ca/cacert.pem, hash pinned per build |
| npm (JS) | 12.2.3 | Artistic-2.0 / MIT deps | registry.npmjs.org tarball, hash pinned |
| shen-launcher, python-main | — | MIT, original SHΞN code | `runtime/src/launcher/` |

GPL compliance: git (GPL-2.0) and bash (GPL-3.0-or-later) are upstream sources
(git has one small bionic patch, `runtime/patches/git-android.patch`) built by
the published recipe, shipped as separate executables, and not linked into the
app or each other. The corresponding source is the exact upstream tags above
plus this repository's `runtime/` directory (`VERSIONS.env` + `scripts/` +
`patches/`), which is public alongside every APK release; that is the written
offer for the GPL components, kept available for as long as the corresponding
APKs are distributed.
