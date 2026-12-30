# SHΞN embedded runtime (Full flavor)

Recipes that build the on-phone OpenCode server + near-Termux toolchain for
arm64-v8a / bionic / Android 11+ (API 30), from pinned, hash-verified sources.
Binaries are built in CI (`.github/workflows/shen-build-release.yml`, `runtime`
job) and placed into the Full flavor's `jniLibs/arm64-v8a/` + `assets/`; they are
never committed (~140 MB). The client contract is [`../RUNTIME_CONTRACT.md`](../RUNTIME_CONTRACT.md);
attribution and GPL source offer are in [`THIRD_PARTY_NOTICES.md`](THIRD_PARTY_NOTICES.md).

| Path | What |
|---|---|
| `VERSIONS.env` | Every pin + SHA-256 (OpenCode 2.7.0, Bun 1.4.4, NDK r28, CPython 3.14.11, git 2.98.0, bash 5.3, toybox 0.8.15, curl 8.24.0, ripgrep 15.2.0, …) |
| `scripts/fetch.sh` | Download + hash-verify every input into `downloads/` |
| `scripts/build-native.sh` | Launcher, static OpenSSL/zlib/PCRE2/Expat, curl, git, toybox, bash, ripgrep |
| `scripts/build-python.sh` | CPython embeddable staging + `libpythonbin.so` |
| `scripts/build-opencode.sh` | `libbun.so` + `libopencode.so` (Android patch, `--skip-web-ui --skip-ripgrep --skip-install`) |
| `scripts/build-ripgrep.sh` | ripgrep alone (Rust `aarch64-linux-android`) |
| `scripts/package.sh` | `assets/shen-runtime.zip` + `shen-runtime.json` + `SHA256SUMS` |
| `scripts/verify.sh` | ELF contract: aarch64, PIE/shared, bionic interp, 16 KB alignment, NEEDED resolvable |
| `patches/` | `opencode-android.patch` (adapted from hi77x/FXYT/BIDZZ-RAWR MIT work), `git-android.patch` |
| `src/launcher/` | Original MIT C sources: argv0 dispatcher + Python main |

Local build (Linux x86_64 host, Bun 1.4.4 and Rust on PATH):

```sh
bash runtime/scripts/fetch.sh
bash runtime/scripts/build-native.sh
bash runtime/scripts/build-python.sh
bash runtime/scripts/build-opencode.sh
bash runtime/scripts/package.sh
bash runtime/scripts/verify.sh
```

Outputs land in `runtime/artifacts/{jniLibs,assets}` (git-ignored). ELF checks do
not prove bionic execution — a device smoke test (server health, `git clone https`,
`curl https`, `bun/npm install`, `python3 -c 'import ssl,sqlite3'`, `pip install`)
gates every release.
