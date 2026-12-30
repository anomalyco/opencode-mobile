# SHΞN embedded runtime — contract between the Android client and the runtime build

This is the exact interface the Full flavor's client code
(`android/app/src/full/kotlin/ai/opencode/app/embedded/`) expects from the runtime
build in [`runtime/`](runtime/) (pinned sources + recipes; binaries are built in CI
and never committed). If this contract changes, change both sides in the same release.

App `ai.opencode.mobilecode.shen`, minSdk 30, targetSdk 37, arm64-v8a only.
`packaging { jniLibs { useLegacyPackaging = true } }` (extractNativeLibs) so every
`lib*.so` below lands in `nativeLibraryDir`, the only place Android allows `execve()`
from at targetSdk ≥ 29. No executable code in assets or app data: extracted files in
app storage are noexec (W^X), so tools are **not** shipped as a zip of executables.

## Where the binaries go in the APK (Full flavor only)

CI places the runtime artifact into `android/app/src/full/jniLibs/arm64-v8a/` and
`android/app/src/full/assets/` before `assembleFullRelease`. The Universal flavor
must contain none of these files.

| file | what | exec as |
|---|---|---|
| `libopencode.so` | OpenCode 2.7.0 server (Bun 1.4.4 `bun-linux-arm64-android`, `--skip-web-ui`) | server process |
| `libbun.so` | bare Bun 1.4.4 Android runtime | `bun` / `node` via launcher |
| `libshen-launcher.so` | argv0 dispatcher (bun/node/npm/npx/python/pip) | symlink farm targets |
| `libtoybox.so` | toybox 0.8.15 multicall coreutils | applet symlinks |
| `libbash.so` | bash 5.3 (GPL-3.0, separate binary) | `bash`, `sh` |
| `libgit.so` | git 2.98.0 (GPL-2.0, separate binary) | `git` |
| `libgit-remote-http.so` | git HTTP/HTTPS transport (both symlink names dispatch on argv0) | via `GIT_EXEC_PATH` |
| `libcurlbin.so` | curl 8.24.0 (not `libcurl.so`: SONAME collision) | `curl` |
| `librg.so` | ripgrep 15.2.0 | `rg` |
| `libpythonbin.so` | `Py_BytesMain` PIE, RUNPATH `$ORIGIN` | `python3` via launcher |
| `libpython3.14.so` | CPython 3.14.11 (python.org Android embeddable) | shared lib |
| `libssl_python.so`, `libcrypto_python.so`, `libsqlite3_python.so` | CPython's bundled deps | shared libs |

All aarch64, PIE or shared, bionic, 16 KB LOAD-aligned (`runtime/scripts/verify.sh`).
They are executed directly, never `dlopen`ed by the app, so executables must be PIE
despite the `.so` name, and AGP must not strip them (`keepDebugSymbols`).

Assets (data only):

- `shen-runtime.zip` — Python stdlib (`python/lib/python3.14/**` incl.
  `lib-dynload/*.so`, which CPython dlopens), git templates
  (`share/git-core/templates`), CA bundle `etc/cacert.pem`, npm JS (`npm/**`),
  shell profile `etc/profile`.
- `shen-runtime.json` — `{version, sha256 of zip, opencode, bun, python, ...}`.
- `THIRD_PARTY_NOTICES.md` — copied from `runtime/THIRD_PARTY_NOTICES.md`.

If `libopencode.so` is absent the client reports "runtime missing", shows an
explanation, and external servers keep working. A release/CI build fails
verification if any file above is missing from the Full APK or present in Universal.

## On-device layout and first-run extraction

```
files/embedded/home/            HOME; workspace files/embedded/home/workspace
files/embedded/home/.config/opencode   XDG_CONFIG_HOME/opencode
files/embedded/runtime-<ver>/   extracted shen-runtime.zip (data, read-only in practice)
files/embedded/bin/             symlink farm (below), first on PATH
files/embedded/tmp/             TMPDIR
files/embedded/logs/server.log  server stdout/stderr (truncated at 2 MB)
nativeLibraryDir/               lib*.so above
```

On first start (and whenever the manifest version changes) the client verifies the
zip's SHA-256 against `shen-runtime.json`, extracts to `runtime-<ver>.tmp`, renames
to `runtime-<ver>` with a `.complete` marker, and deletes older `runtime-*` dirs.
An interrupted extraction is discarded and retried. Nothing user-owned lives in the
runtime directory; user data (sessions, config, workspace, installed packages)
lives under `HOME` so it survives runtime updates and flavor switches. Shared
storage is only touched with the user's permission, through the app.

Symlink farm in `files/embedded/bin` (rebuilt each launch):
`bun,bunx,node,nodejs,npm,npx,python,python3,python3.14,pip,pip3 -> libshen-launcher.so`;
`bash,sh -> libbash.so`; `git -> libgit.so`;
`git-remote-https,git-remote-http -> libgit-remote-http.so`;
`curl -> libcurlbin.so`; `rg -> librg.so`; toybox applets (`ls cp mv rm mkdir cat
grep sed awk find tar gzip head tail wc sort uniq cut tr xargs chmod ln readlink
env printf test true false echo pwd date sleep kill ps df du stat touch basename
dirname diff patch …`) `-> libtoybox.so`. `sh` is bash, never toybox (no toysh).
`/system/bin` stays on PATH after the farm for Android tools (getprop…).

Tools must not assume a Termux prefix (`/data/data/com.termux/...`) or any absolute
install path: the runtime directory name contains the version and changes between
releases. Relocatable binaries only.

## Process launch

Working directory: `files/embedded/home/workspace` (created if missing). The pid is
recorded in `files/embedded/server.pid`; on the next start a leftover process is
killed only if `/proc/<pid>/cmdline` contains `libopencode.so`.

Exact argv (password is **never** in argv; flags verified against opencode 2.7.0
`packages/cli/src/commands/commands.ts`):

```
<nativeLibraryDir>/libopencode.so serve --hostname 127.0.0.1 --port <ephemeral port>
```

- Loopback only. The port is a free ephemeral port chosen by the client.
- The client polls `GET http://127.0.0.1:<port>/api/info` with Basic auth
  (`opencode` : per-boot password), 3.5 s timeout per attempt, for up to 90 s,
  and only then connects the UI. First run includes extraction before launch.
- The password is 32 random bytes (base64url), generated per boot, passed only via
  the environment, never persisted and never written to a file. The embedded server
  is never saved with the external servers.

## Environment (complete — the client clears the inherited environment)

| Variable | Value |
| --- | --- |
| `HOME` / `SHEN_HOME` | `files/embedded/home` |
| `OPENCODE_WORKSPACE` | `files/embedded/home/workspace` |
| `XDG_CONFIG_HOME` | `$HOME/.config` |
| `XDG_DATA_HOME` | `$HOME/.local/share` |
| `XDG_CACHE_HOME` | `$HOME/.cache` |
| `TMPDIR` | `files/embedded/tmp` |
| `PATH` | `files/embedded/bin:/system/bin:/system/xbin` |
| `LD_LIBRARY_PATH` | `nativeLibraryDir` (Python extension modules find `*_python` libs) |
| `SHELL`, `npm_config_script_shell` | `files/embedded/bin/bash` |
| `OPENCODE_SERVER_PASSWORD` | per-boot random password (Basic auth; verified env name in 2.7.0 `packages/cli/src/env.ts`) |
| `OPENCODE_SERVER_USERNAME` | `opencode` (not read by 2.7.0 — username is hardcoded server-side; set for child tooling) |
| `OPENCODE_VERSION` | `2.7.0` |
| `OPENCODE_CHANNEL` | `latest` |
| `OPENCODE_DISABLE_AUTOUPDATE` | `1` (verified in 2.7.0 `packages/cli/src/services/updater.ts`; no self-update in APK) |
| `SHEN_NATIVE_DIR` | `nativeLibraryDir` |
| `SHEN_RUNTIME_DIR` | extracted runtime directory |
| `SHEN_BIN_DIR` | `files/embedded/bin` |
| `GIT_EXEC_PATH` | `files/embedded/bin` |
| `GIT_TEMPLATE_DIR` | `<runtimeDir>/share/git-core/templates` |
| `GIT_CONFIG_NOSYSTEM` | `1` |
| `SSL_CERT_FILE`, `GIT_SSL_CAINFO`, `CURL_CA_BUNDLE`, `REQUESTS_CA_BUNDLE` | `<runtimeDir>/etc/cacert.pem` |
| `PYTHONHOME` | `<runtimeDir>/python` |
| `PYTHONPATH`, `PIP_TARGET` | `$HOME/.local/lib/python3.14/site-packages` |
| `BUN_INSTALL` | `$HOME/.bun` |
| `TERM` / `LANG` | `xterm-256color` / `C.UTF-8` |

`OPENCODE_VERSION`/`OPENCODE_CHANNEL` are compile-time defines in the server
binary (`packages/cli/src/version.ts`); CI sets them at build time
(`2.7.0` / `latest`) and the client sets the same values in the environment for
consistency. Free models are rejected if the server reports a dev/local channel.

## Agent package installs (must work, phase 1)

- JS/TS: `bun install`, `bun add`, `bunx`, `npm install` (real npm JS run by
  Bun-as-node), `npx`. Lifecycle scripts run under `files/embedded/bin/bash`.
  Native `.node` addons for android-arm64 only; glibc/musl prebuilds will not
  load — expected, and surfaced, not hidden.
- Python: `pip install <pkg>` → `PIP_TARGET` in app storage; pure-Python and
  `android_*_arm64_v8a` wheels work. `python3 -m venv` also works. Sdists needing
  a C compiler fail: no compiler ships phase 1.
- Downloads go to app storage only; nothing installs into the runtime dir.

## Lifecycle the runtime must tolerate

- **Stop**: SIGTERM to the server process (notification Stop button, or the app
  switching away after a failed start), SIGKILL after 3 s. Do not daemonize or
  double-fork — the client tracks the child pid it started.
- **Crash restart**: an unexpected exit is restarted up to 3 times with 1 s/2 s/4 s
  backoff, each time with a **new port and new password**; the client reconnects
  the UI to the new endpoint. A run longer than 5 minutes resets the restart count.
- **Foreground service**: while running, an ongoing notification (Stop action) is
  shown; `specialUse` type on Android 14+. A partial wake lock is held only while a
  session is open on the embedded server.
- **External servers are unaffected**: starting/stopping the embedded server never
  touches saved external servers or pairing. Both can be reachable at once (e.g. a
  Termux server on 4096 and the embedded one on its ephemeral port).

## Honest limits (phase 1)

App UID, no root, no Termux `pkg` repo, no Termux:API, no PTY (opencode-pty has
no Android build; shell tool runs non-interactive), no LSP/formatters that need
native binaries, file watcher degraded (no parcel-watcher Android binding), fff
search falls back to ripgrep, no C/C++/Rust compiler, process lifetime tied to the
app (foreground service). Python extension modules are dlopen()ed from extracted
data — device-verify at targetSdk 37; fallback is renaming lib-dynload modules to
`libpy_<name>.so` in jniLibs plus an import hook (see `runtime/scripts/build-python.sh`).

## Versioning

Pins live in `runtime/VERSIONS.env` (every download SHA-256-verified by
`runtime/scripts/fetch.sh`). The manifest version versions the extracted data;
bump it whenever tools change and extraction follows automatically. The server
binary itself is replaced by installing a newer APK — same package
(`ai.opencode.mobilecode.shen`), same signing key, higher versionCode.
