/* SHΞN runtime launcher (MIT, original code for this project).
 *
 * Why this exists: Android (targetSdk >= 29) refuses execve() of files in
 * app-writable storage, and shell-script wrappers in filesDir are therefore
 * unreliable when spawned by the server. Executable code must live in
 * nativeLibraryDir (jniLibs, useLegacyPackaging=true). Symlinks in
 * files/bin pointing at a nativeLibraryDir ELF *do* execute (the final
 * inode is what SELinux checks).
 *
 * So files/bin/{bun,node,npm,npx,python,python3,pip,pip3} are symlinks to
 * libshen-launcher.so and this program dispatches on argv[0], sets the
 * environment the real binary needs, and execve()s it. No script wrappers.
 *
 * Environment contract (set by the Android host for the server process and
 * inherited by agent shell commands):
 *   SHEN_NATIVE_DIR   nativeLibraryDir (fallback: dirname(/proc/self/exe))
 *   SHEN_RUNTIME_DIR  extracted runtime data (files/runtime/<ver>)
 *   SHEN_HOME         app home (files/home); HOME is also set to this
 *   SHEN_BIN_DIR      files/bin (symlink farm)
 */
#define _GNU_SOURCE
#include <libgen.h>
#include <limits.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

static char native_dir[PATH_MAX];
static char runtime_dir[PATH_MAX];

static const char *base_name(const char *p) {
  const char *s = strrchr(p, '/');
  return s ? s + 1 : p;
}

static void join(char *out, size_t n, const char *a, const char *b) {
  snprintf(out, n, "%s/%s", a, b);
}

static int exec_target(const char *path, char *const argv[]) {
  execv(path, argv);
  fprintf(stderr, "shen-launcher: cannot exec %s: ", path);
  perror("");
  return 127;
}

/* Build a new argv: [prog, fixed..., original args...] */
static char **build_argv(const char *prog, const char *const *fixed,
                         int nfixed, int argc, char **argv) {
  char **out = calloc((size_t)(nfixed + argc + 1), sizeof(char *));
  if (!out) return NULL;
  out[0] = (char *)prog;
  for (int i = 0; i < nfixed; i++) out[1 + i] = (char *)fixed[i];
  for (int i = 1; i < argc; i++) out[nfixed + i] = argv[i];
  out[nfixed + argc] = NULL;
  return out;
}

int main(int argc, char **argv) {
  const char *name = base_name(argv[0]);

  const char *nd = getenv("SHEN_NATIVE_DIR");
  if (nd && *nd) {
    snprintf(native_dir, sizeof(native_dir), "%s", nd);
  } else {
    ssize_t len = readlink("/proc/self/exe", native_dir, sizeof(native_dir) - 1);
    if (len < 0) { perror("shen-launcher: /proc/self/exe"); return 127; }
    native_dir[len] = '\0';
    char *slash = strrchr(native_dir, '/');
    if (slash) *slash = '\0';
  }
  /* Python extension modules (extracted data) need libssl_python.so etc.
   * from nativeLibraryDir; make sure it is on the library path. */
  {
    const char *old = getenv("LD_LIBRARY_PATH");
    char buf[PATH_MAX * 2];
    if (!old || !strstr(old, native_dir)) {
      snprintf(buf, sizeof(buf), "%s%s%s", native_dir, old ? ":" : "", old ? old : "");
      setenv("LD_LIBRARY_PATH", buf, 1);
    }
  }
  const char *rd = getenv("SHEN_RUNTIME_DIR");
  if (rd && *rd) snprintf(runtime_dir, sizeof(runtime_dir), "%s", rd);

  char target[PATH_MAX];

  if (!strcmp(name, "bun") || !strcmp(name, "bunx")) {
    join(target, sizeof(target), native_dir, "libbun.so");
    if (!strcmp(name, "bunx")) {
      const char *fixed[] = {"x"};
      return exec_target(target, build_argv("bun", fixed, 1, argc, argv));
    }
    return exec_target(target, build_argv("bun", NULL, 0, argc, argv));
  }

  if (!strcmp(name, "node") || !strcmp(name, "nodejs")) {
    join(target, sizeof(target), native_dir, "libbun.so");
    /* Bare Bun named "node" rejects --version; answer with the Node
     * compatibility version Bun reports as process.version. */
    if (argc == 2 && (!strcmp(argv[1], "--version") || !strcmp(argv[1], "-v"))) {
      const char *fixed[] = {"-e", "console.log(process.version)"};
      char *fake[] = {(char *)"node", NULL};
      return exec_target(target, build_argv("bun", fixed, 2, 1, fake));
    }
    return exec_target(target, build_argv("node", NULL, 0, argc, argv));
  }

  if (!strcmp(name, "npm") || !strcmp(name, "npx")) {
    /* Real npm (bundled JS, extracted runtime data) run by Bun-as-node.
     * Lifecycle scripts get our sh via npm_config_script_shell, set by host. */
    join(target, sizeof(target), native_dir, "libbun.so");
    char cli[PATH_MAX];
    snprintf(cli, sizeof(cli), "%s/npm/bin/%s-cli.js", runtime_dir,
             !strcmp(name, "npm") ? "npm" : "npx");
    const char *fixed[] = {cli};
    return exec_target(target, build_argv("node", fixed, 1, argc, argv));
  }

  if (!strncmp(name, "python", 6)) {
    join(target, sizeof(target), native_dir, "libpythonbin.so");
    /* PYTHONHOME/PYTHONPATH/SSL_CERT_FILE are set by the host; set defaults
     * here so a bare invocation from any shell still works. */
    if (runtime_dir[0]) {
      if (!getenv("PYTHONHOME")) {
        char py[PATH_MAX];
        join(py, sizeof(py), runtime_dir, "python");
        setenv("PYTHONHOME", py, 1);
      }
      if (!getenv("SSL_CERT_FILE")) {
        char ca[PATH_MAX];
        join(ca, sizeof(ca), runtime_dir, "etc/cacert.pem");
        setenv("SSL_CERT_FILE", ca, 1);
      }
    }
    setenv("PYTHONDONTWRITEBYTECODE", "0", 0);
    return exec_target(target, build_argv(name, NULL, 0, argc, argv));
  }

  if (!strncmp(name, "pip", 3)) {
    /* pip is `python -m pip`; the venv/site-packages location comes from
     * PIP_TARGET / PYTHONPATH set by the host (workspace-local installs). */
    join(target, sizeof(target), native_dir, "libpythonbin.so");
    if (runtime_dir[0] && !getenv("PYTHONHOME")) {
      char py[PATH_MAX];
      join(py, sizeof(py), runtime_dir, "python");
      setenv("PYTHONHOME", py, 1);
    }
    const char *fixed[] = {"-m", "pip"};
    return exec_target(target, build_argv("python3", fixed, 2, argc, argv));
  }

  fprintf(stderr, "shen-launcher: unknown applet '%s'\n", name);
  return 127;
}
