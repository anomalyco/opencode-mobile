package ai.opencode.app.embedded

import ai.opencode.core.dependencies.AppContext
import ai.opencode.core.dependencies.dependency
import ai.opencode.core.log.AppLog
import ai.opencode.server.OpenCodeServer
import ai.opencode.server.ShenEmbeddedServer
import android.content.Context
import android.content.Intent
import android.os.PowerManager
import android.system.Os
import androidx.core.content.ContextCompat
import java.io.File
import java.net.HttpURLConnection
import java.net.InetAddress
import java.net.ServerSocket
import java.net.URL
import java.security.SecureRandom
import java.util.Base64
import java.util.concurrent.TimeUnit
import java.security.MessageDigest
import java.util.zip.ZipInputStream
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableSharedFlow
import kotlinx.coroutines.flow.SharedFlow
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext

/**
 * Runs the embedded OpenCode server as a child process (Full flavor only).
 *
 * Contract with the runtime build (RUNTIME_CONTRACT.md at the repo root, recipes in
 * `runtime/`): every executable is a `lib*.so` in the native library dir — the only
 * place Android lets an app exec from at targetSdk >= 29 — and `assets/shen-runtime.zip`
 * holds data only (Python stdlib, npm JS, git templates, CA bundle), extracted on first
 * run. `files/embedded/bin` is a symlink farm onto the native executables, first on PATH.
 * The password is random per boot and passed only through the environment, never argv.
 * Loopback only: the client connects to 127.0.0.1 with Basic auth, no pairing.
 */
object EmbeddedServerManager : EmbeddedServerClient {
    private const val SERVER_BINARY = "libopencode.so"
    private const val RUNTIME_ASSET = "shen-runtime.zip"
    private const val RUNTIME_MANIFEST = "shen-runtime.json"
    // Pinned embedded server (runtime/VERSIONS.env). OPENCODE_VERSION/CHANNEL are
    // compile-time defines in the server binary; the env copies below keep any
    // child tooling that reads them consistent. Free models are rejected if the
    // server reports a dev/local channel, so channel stays "latest".
    private const val OPENCODE_VERSION = "2.7.0"
    private const val OPENCODE_CHANNEL = "latest"
    private const val MAX_RESTARTS = 3
    private const val PROBE_TIMEOUT_MS = 3_500
    private const val START_DEADLINE_MS = 90_000L
    private const val STABLE_RUN_MS = 5 * 60_000L

    private val mutex = Mutex()
    private val restartedFlow = MutableSharedFlow<OpenCodeServer>(extraBufferCapacity = 4)
    override val restarted: SharedFlow<OpenCodeServer> = restartedFlow

    @Volatile private var process: Process? = null
    @Volatile private var server: OpenCodeServer? = null
    @Volatile private var stopping = false
    @Volatile private var sessionActive = false
    private var restartCount = 0
    private var startedAtMs = 0L
    private var wakeLock: PowerManager.WakeLock? = null

    private val context: Context get() = dependency(AppContext)
    private val nativeDir: File get() = File(context.applicationInfo.nativeLibraryDir)
    private val baseDir: File get() = File(context.filesDir, "embedded")
    private val homeDir: File get() = File(baseDir, "home")
    private val workspaceDir: File get() = File(homeDir, "workspace")
    private val pidFile: File get() = File(baseDir, "server.pid")
    private val logFile: File get() = File(baseDir, "logs/server.log")
    private val binDir: File get() = File(baseDir, "bin")

    override fun runtimeAvailability(): EmbeddedAvailability =
        if (File(nativeDir, SERVER_BINARY).canExecute() || File(nativeDir, SERVER_BINARY).exists()) {
            EmbeddedAvailability.Available
        } else {
            EmbeddedAvailability.RuntimeMissing
        }

    override fun current(): OpenCodeServer? = server?.takeIf { process?.isAlive == true }

    override suspend fun start(): Result<OpenCodeServer> = mutex.withLock {
        current()?.let { return Result.success(it) }
        if (runtimeAvailability() != EmbeddedAvailability.Available) {
            return Result.failure(IllegalStateException("The embedded runtime is not in this APK."))
        }
        stopping = false
        restartCount = 0
        runCatching { withContext(Dispatchers.IO) { startLocked() } }
            .onFailure { AppLog.app.error { "Embedded server start failed: ${it.message}" } }
    }

    override fun stop() {
        stopping = true
        val running = process
        process = null
        server = null
        releaseWakeLock()
        runCatching { running?.destroy() }
        Thread {
            runCatching {
                if (running != null && !running.waitFor(3, TimeUnit.SECONDS)) running.destroyForcibly()
            }
        }.apply { isDaemon = true }.start()
        pidFile.delete()
        runCatching { context.stopService(Intent(context, EmbeddedServerService::class.java)) }
        AppLog.app.notice { "Embedded server stopped" }
    }

    override fun setSessionActive(active: Boolean) {
        sessionActive = active
        if (active && process?.isAlive == true) acquireWakeLock() else if (!active) releaseWakeLock()
    }

    /** Caller holds [mutex] (or is the restart monitor, which re-acquires it). */
    private suspend fun startLocked(): OpenCodeServer {
        cleanupStaleProcess()
        val runtimeDir = extractRuntimeIfNeeded()
        buildSymlinkFarm()
        homeDir.mkdirs()
        workspaceDir.mkdirs()
        File(baseDir, "tmp").mkdirs()
        logFile.parentFile?.mkdirs()
        if (logFile.exists() && logFile.length() > 2_000_000) logFile.writeText("")

        val port = freeLoopbackPort()
        val password = randomPassword()
        val binary = File(nativeDir, SERVER_BINARY)
        val builder = ProcessBuilder(
            binary.absolutePath, "serve",
            "--hostname", "127.0.0.1",
            "--port", port.toString(),
        )
        builder.directory(workspaceDir)
        builder.redirectErrorStream(true)
        builder.redirectOutput(ProcessBuilder.Redirect.appendTo(logFile))
        builder.environment().apply {
            clear()
            putAll(runtimeEnvironment(runtimeDir, password))
        }

        // Foreground service first, so the process is never running without its notification.
        ContextCompat.startForegroundService(
            context,
            Intent(context, EmbeddedServerService::class.java).setAction(EmbeddedServerService.ACTION_START),
        )
        val child = builder.start()
        process = child
        startedAtMs = System.currentTimeMillis()
        pidOf(child)?.let { pid -> runCatching { pidFile.writeText(pid.toString()) } }
        val endpoint = ShenEmbeddedServer.at(port, password)
        server = endpoint
        AppLog.app.notice { "Embedded server starting on loopback port $port" }

        val deadline = System.currentTimeMillis() + START_DEADLINE_MS
        while (System.currentTimeMillis() < deadline) {
            if (!child.isAlive) {
                server = null
                process = null
                error("The embedded server exited during start. ${logTail(password)}")
            }
            if (probe(endpoint)) {
                AppLog.app.notice { "Embedded server ready" }
                EmbeddedServerService.notifyRunning(context)
                if (sessionActive) acquireWakeLock()
                watchForCrash(child)
                return endpoint
            }
            delay(250)
        }
        stop()
        error("The embedded server did not answer /api/info in time. ${logTail(password)}")
    }

    /** One `GET /api/info` with Basic auth; [PROBE_TIMEOUT_MS] per attempt. */
    private fun probe(endpoint: OpenCodeServer): Boolean = runCatching {
        val connection = URL(endpoint.url + "/api/info").openConnection() as HttpURLConnection
        try {
            connection.connectTimeout = PROBE_TIMEOUT_MS
            connection.readTimeout = PROBE_TIMEOUT_MS
            connection.requestMethod = "GET"
            val auth = Base64.getEncoder()
                .encodeToString("${endpoint.username}:${endpoint.password}".toByteArray(Charsets.UTF_8))
            connection.setRequestProperty("Authorization", "Basic $auth")
            connection.responseCode == 200
        } finally {
            connection.disconnect()
        }
    }.getOrDefault(false)

    private fun watchForCrash(child: Process) {
        Thread {
            val exit = runCatching { child.waitFor() }.getOrDefault(-1)
            if (stopping || process !== child) return@Thread
            process = null
            server = null
            releaseWakeLock()
            if (System.currentTimeMillis() - startedAtMs > STABLE_RUN_MS) restartCount = 0
            if (restartCount >= MAX_RESTARTS) {
                AppLog.app.error { "Embedded server crashed (exit $exit); restart cap reached" }
                runCatching { context.stopService(Intent(context, EmbeddedServerService::class.java)) }
                return@Thread
            }
            restartCount++
            val backoffMs = 1_000L shl (restartCount - 1)
            AppLog.app.error { "Embedded server crashed (exit $exit); restart $restartCount/$MAX_RESTARTS in ${backoffMs}ms" }
            Thread.sleep(backoffMs)
            if (stopping) return@Thread
            kotlinx.coroutines.runBlocking {
                mutex.withLock {
                    if (!stopping && current() == null) {
                        runCatching { withContext(Dispatchers.IO) { startLocked() } }
                            .onSuccess { restartedFlow.tryEmit(it) }
                            .onFailure { AppLog.app.error { "Embedded server restart failed: ${it.message}" } }
                    }
                }
            }
        }.apply { isDaemon = true; name = "shen-embedded-watch" }.start()
    }

    private fun runtimeEnvironment(runtimeDir: File?, password: String): Map<String, String> {
        val sitePackages = File(homeDir, ".local/lib/python3.14/site-packages")
        val env = mutableMapOf(
            "HOME" to homeDir.absolutePath,
            "OPENCODE_WORKSPACE" to workspaceDir.absolutePath,
            "XDG_CONFIG_HOME" to File(homeDir, ".config").absolutePath,
            "XDG_DATA_HOME" to File(homeDir, ".local/share").absolutePath,
            "XDG_CACHE_HOME" to File(homeDir, ".cache").absolutePath,
            "TMPDIR" to File(baseDir, "tmp").absolutePath,
            "PATH" to "${binDir.absolutePath}:/system/bin:/system/xbin",
            // Python extension modules (extracted data) find libssl_python.so
            // and friends in the native library dir.
            "LD_LIBRARY_PATH" to nativeDir.absolutePath,
            "SHELL" to File(binDir, "bash").absolutePath,
            // Username is hardcoded "opencode" in the server (packages/server
            // auth); OPENCODE_SERVER_USERNAME is not read by 2.7.0 and is set
            // only so child tooling sees the same identity the client uses.
            "OPENCODE_SERVER_USERNAME" to ShenEmbeddedServer.USERNAME,
            "OPENCODE_SERVER_PASSWORD" to password,
            "OPENCODE_VERSION" to OPENCODE_VERSION,
            "OPENCODE_CHANNEL" to OPENCODE_CHANNEL,
            // No self-update inside the APK (verified env name in 2.7.0
            // packages/cli/src/services/updater.ts).
            "OPENCODE_DISABLE_AUTOUPDATE" to "1",
            "SHEN_NATIVE_DIR" to nativeDir.absolutePath,
            "SHEN_HOME" to homeDir.absolutePath,
            "SHEN_BIN_DIR" to binDir.absolutePath,
            "GIT_EXEC_PATH" to binDir.absolutePath,
            "GIT_CONFIG_NOSYSTEM" to "1",
            "PYTHONPATH" to sitePackages.absolutePath,
            "PIP_TARGET" to sitePackages.absolutePath,
            "npm_config_script_shell" to File(binDir, "bash").absolutePath,
            "BUN_INSTALL" to File(homeDir, ".bun").absolutePath,
            "TERM" to "xterm-256color",
            "LANG" to "C.UTF-8",
        )
        runtimeDir?.let { dir ->
            env["SHEN_RUNTIME_DIR"] = dir.absolutePath
            val ca = File(dir, "etc/cacert.pem")
            if (ca.exists()) {
                env["SSL_CERT_FILE"] = ca.absolutePath
                env["GIT_SSL_CAINFO"] = ca.absolutePath
                env["CURL_CA_BUNDLE"] = ca.absolutePath
                env["REQUESTS_CA_BUNDLE"] = ca.absolutePath
            }
            val templates = File(dir, "share/git-core/templates")
            if (templates.exists()) env["GIT_TEMPLATE_DIR"] = templates.absolutePath
            val pythonHome = File(dir, "python")
            if (pythonHome.exists()) env["PYTHONHOME"] = pythonHome.absolutePath
        }
        return env
    }

    /**
     * `files/embedded/bin` symlink farm onto the native executables, rebuilt on
     * every start (cheap, and self-heals after an APK update moves
     * nativeLibraryDir). Symlinks in app storage pointing at a nativeLibraryDir
     * ELF execute fine; the ELF itself must never live in app storage (W^X).
     */
    private fun buildSymlinkFarm() {
        binDir.mkdirs()
        val links = mutableMapOf<String, String>()
        for (name in listOf("bun", "bunx", "node", "nodejs", "npm", "npx",
                "python", "python3", "python3.14", "pip", "pip3")) {
            links[name] = "libshen-launcher.so"
        }
        links["bash"] = "libbash.so"
        links["sh"] = "libbash.so"
        links["git"] = "libgit.so"
        links["git-remote-https"] = "libgit-remote-http.so"
        links["git-remote-http"] = "libgit-remote-http.so"
        links["curl"] = "libcurlbin.so"
        links["rg"] = "librg.so"
        // Toybox applets (defconfig minus su/login). `sh` is bash, never toybox.
        for (name in listOf("ls", "cp", "mv", "rm", "mkdir", "rmdir", "cat", "grep",
                "egrep", "fgrep", "sed", "awk", "find", "tar", "gzip", "gunzip",
                "head", "tail", "wc", "sort", "uniq", "cut", "tr", "xargs", "chmod",
                "chown", "ln", "readlink", "env", "printf", "test", "true", "false",
                "echo", "pwd", "date", "sleep", "kill", "ps", "df", "du", "stat",
                "touch", "basename", "dirname", "diff", "patch", "which", "whoami",
                "hostname", "uname", "id", "tee", "yes", "seq", "expr", "cmp",
                "comm", "expand", "fold", "join", "paste", "rev", "tac", "nl",
                "od", "hexdump", "md5sum", "sha1sum", "sha256sum", "base64",
                "realpath", "mktemp", "timeout", "nohup", "nice", "printenv",
                "clear", "reset", "stty", "tty", "groups", "logname", "uptime",
                "free", "sync")) {
            if (name !in links) links[name] = "libtoybox.so"
        }
        for ((name, target) in links) {
            val dest = File(nativeDir, target)
            if (!dest.exists()) continue
            val link = File(binDir, name)
            runCatching {
                if (link.exists() || isSymlink(link)) link.delete()
                Os.symlink(dest.absolutePath, link.absolutePath)
            }.onFailure { AppLog.app.error { "Could not link $name: ${it.message}" } }
        }
    }

    private fun isSymlink(file: File): Boolean =
        runCatching { Os.lstat(file.absolutePath).st_mode and 0xF000 == 0xA000 }.getOrDefault(false)

    /**
     * First-run extraction of `assets/shen-runtime.zip` (data only; executables
     * live in the native library dir) to `files/embedded/runtime-<version>/`,
     * SHA-256-verified against `assets/shen-runtime.json`, atomically via a
     * `.tmp` sibling and a `.complete` marker. Returns null when the asset is
     * absent: the server still runs, without the bundled tool data.
     */
    private fun extractRuntimeIfNeeded(): File? {
        val manifest = runCatching {
            context.assets.open(RUNTIME_MANIFEST).bufferedReader().use { it.readText() }
        }.getOrNull() ?: return null
        val version = Regex(""""version"\s*:\s*"([^"]+)"""").find(manifest)?.groupValues?.get(1)
            ?.replace(Regex("[^A-Za-z0-9.+_-]"), "_") ?: return null
        val expectedSha = Regex(""""sha256"\s*:\s*"([0-9a-fA-F]{64})"""").find(manifest)?.groupValues?.get(1)
        val target = File(baseDir, "runtime-$version")
        if (File(target, ".complete").exists()) return target
        if (expectedSha != null) {
            val digest = MessageDigest.getInstance("SHA-256")
            context.assets.open(RUNTIME_ASSET).use { input ->
                val buffer = ByteArray(64 * 1024)
                while (true) {
                    val read = input.read(buffer)
                    if (read < 0) break
                    digest.update(buffer, 0, read)
                }
            }
            val actual = digest.digest().joinToString("") { "%02x".format(it) }
            check(actual.equals(expectedSha, ignoreCase = true)) {
                "Embedded runtime archive checksum mismatch."
            }
        }
        val tmp = File(baseDir, "runtime-$version.tmp")
        tmp.deleteRecursively()
        tmp.mkdirs()
        ZipInputStream(context.assets.open(RUNTIME_ASSET)).use { zip ->
            while (true) {
                val entry = zip.nextEntry ?: break
                val out = File(tmp, entry.name)
                require(out.canonicalPath.startsWith(tmp.canonicalPath + File.separator)) {
                    "Runtime archive entry escapes its directory: ${entry.name}"
                }
                if (entry.isDirectory) {
                    out.mkdirs()
                } else {
                    out.parentFile?.mkdirs()
                    out.outputStream().use { zip.copyTo(it) }
                }
                zip.closeEntry()
            }
        }
        File(tmp, ".complete").writeText(version)
        target.deleteRecursively()
        check(tmp.renameTo(target)) { "Could not install the embedded runtime." }
        baseDir.listFiles()?.filter { it.name.startsWith("runtime-") && it != target }
            ?.forEach { it.deleteRecursively() }
        AppLog.app.notice { "Embedded runtime extracted" }
        return target
    }

    /** Kills a server left behind by a previous app process, verified by its cmdline. */
    private fun cleanupStaleProcess() {
        val pid = runCatching { pidFile.readText().trim().toInt() }.getOrNull() ?: return
        pidFile.delete()
        val cmdline = runCatching { File("/proc/$pid/cmdline").readText() }.getOrNull() ?: return
        if (cmdline.contains(SERVER_BINARY)) {
            AppLog.app.notice { "Stopping stale embedded server pid=$pid" }
            android.os.Process.killProcess(pid)
        }
    }

    private fun freeLoopbackPort(): Int =
        ServerSocket(0, 1, InetAddress.getByName("127.0.0.1")).use { it.localPort }

    private fun randomPassword(): String {
        val bytes = ByteArray(32)
        SecureRandom().nextBytes(bytes)
        return Base64.getUrlEncoder().withoutPadding().encodeToString(bytes)
    }

    private fun pidOf(child: Process): Int? = runCatching {
        val field = child.javaClass.getDeclaredField("pid")
        field.isAccessible = true
        field.getInt(child).takeIf { it > 0 }
    }.getOrNull()

    private fun logTail(password: String): String {
        val tail = runCatching { logFile.readLines().takeLast(5).joinToString(" ") }.getOrDefault("")
        val clean = tail.replace(password, "•••").take(400)
        return if (clean.isBlank()) "" else "Last log: $clean"
    }

    private fun acquireWakeLock() {
        if (wakeLock?.isHeld == true) return
        val power = context.getSystemService(Context.POWER_SERVICE) as? PowerManager ?: return
        wakeLock = power.newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "opencode-shen:embedded-session")
            .apply { setReferenceCounted(false); acquire(4 * 60 * 60 * 1_000L) }
    }

    private fun releaseWakeLock() {
        runCatching { if (wakeLock?.isHeld == true) wakeLock?.release() }
        wakeLock = null
    }
}
