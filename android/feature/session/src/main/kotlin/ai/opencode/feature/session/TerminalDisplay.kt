package ai.opencode.feature.session

import ai.opencode.core.R as CoreR
import ai.opencode.core.log.AppLog
import android.annotation.SuppressLint
import android.content.Context
import android.os.Handler
import android.os.Looper
import android.util.Base64
import android.view.View
import android.view.ViewGroup
import android.view.inputmethod.InputMethodManager
import android.webkit.RenderProcessGoneDetail
import android.webkit.WebResourceRequest
import android.webkit.WebResourceResponse
import android.webkit.WebView
import android.webkit.WebViewClient
import android.widget.FrameLayout
import androidx.compose.runtime.Stable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import kotlinx.coroutines.android.awaitFrame
import org.json.JSONObject
import java.io.InputStream
import kotlin.math.floor
import kotlin.math.max

internal data class TerminalGrid(val cols: Int, val rows: Int)

internal enum class TerminalKey {
    Escape, Tab, ShiftTab, Enter, Backspace, Delete, Up, Down, Left, Right,
    Home, End, PageUp, PageDown, Insert, F1, F2, F3, F4, F5, F6, F7, F8, F9, F10, F11, F12,
}

// Keep one WebView through expansion and IME changes; batch output on the main thread.
@Stable
internal class TerminalDisplay {
    var localGrid: TerminalGrid? by mutableStateOf(null)
        private set

    var ctrlLatched: Boolean by mutableStateOf(false)

    internal var onTap: () -> Unit = {}
    internal var onInput: (String) -> Unit = {}
    internal var onNeedsReplay: () -> Unit = {}

    private sealed interface Op {
        class Write(val bytes: ByteArray) : Op
        class Resize(val cols: Int, val rows: Int, val checkpoint: ByteArray?, val reset: Boolean) : Op
    }

    private var queuedBytes = 0
    private val ops = ArrayDeque<Op>()
    private var posted = false
    private val main = Handler(Looper.getMainLooper())

    private var view: TerminalWebView? = null
    private var pageReady = false
    private var inFlight = false
    private var busy = false
    private var released = false
    private var cellWidth = 0f
    private var cellHeight = 0f
    private var measuring = false

    private var fontSize = 12f
    private var theme = JSONObject()
    private var background = 0
    private var inputEnabled = false

    internal var applicationCursor = false
        private set
    internal var bracketedPaste = false
        private set

    fun resize(cols: Int, rows: Int, checkpoint: ByteArray? = null, reset: Boolean = false) {
        enqueue(Op.Resize(max(1, cols), max(1, rows), checkpoint, reset))
    }

    suspend fun write(bytes: ByteArray) {
        if (bytes.isEmpty()) return
        // Let a slow renderer apply backpressure to the socket during large builds.
        while (queuedBytes >= BATCH_BYTES) awaitFrame()
        queuedBytes += bytes.size
        enqueue(Op.Write(bytes))
    }

    fun sendKey(key: TerminalKey) {
        val ctrl = takeCtrl()
        val text = TerminalKeyEncoding.encode(key, ctrl = ctrl, applicationCursor = applicationCursor)
        input(text)
    }

    private fun paste(text: String) {
        var body = text
        if (bracketedPaste) {
            body = "\u001b[200~" + body.replace("\u001b", "") + "\u001b[201~"
        }
        input(body)
    }

    fun showKeyboard() {
        val view = view ?: return
        if (!inputEnabled) return
        view.isFocusable = true
        view.isFocusableInTouchMode = true
        view.requestFocus()
        val imm = view.context.getSystemService(InputMethodManager::class.java) ?: return
        view.post {
            imm.showSoftInput(view, 0)
        }
    }

    fun hideKeyboard() {
        val view = view ?: return
        val imm = view.context.getSystemService(InputMethodManager::class.java) ?: return
        imm.hideSoftInputFromWindow(view.windowToken, 0)
    }

    internal fun takeCtrl(): Boolean {
        if (!ctrlLatched) return false
        ctrlLatched = false
        return true
    }

    internal fun type(text: String) {
        if (text.isEmpty()) return
        val normalized = text.replace("\r\n", "\r").replace('\n', '\r')
        if (normalized.length > 1 && '\r' in normalized) {
            paste(normalized)
            return
        }
        if (normalized.length == 1 && takeCtrl()) {
            input(TerminalKeyEncoding.control(normalized[0]) ?: normalized)
            return
        }
        input(normalized)
    }

    internal fun input(text: String) {
        if (!inputEnabled || text.isEmpty()) return
        onInput(text)
    }

    internal fun configure(fontSize: Float, theme: JSONObject, background: Int) {
        val fontChanged = fontSize != this.fontSize
        val themeChanged = theme !== this.theme
        this.fontSize = fontSize
        this.theme = theme
        this.background = background
        val view = view ?: return
        if (!fontChanged && !themeChanged) return
        view.setBackgroundColor(background)
        if (!pageReady) return
        view.evaluateJavascript("T.options(${pageConfig()})", null)
        if (fontChanged) {
            cellWidth = 0f
            cellHeight = 0f
            measure()
        }
    }

    internal fun enableInput(enabled: Boolean) {
        if (enabled == inputEnabled) return
        inputEnabled = enabled
        if (!enabled) ctrlLatched = false
        val view = view ?: return
        view.inputEnabled = inputEnabled
        view.isFocusable = inputEnabled
        view.isFocusableInTouchMode = inputEnabled
        if (pageReady) view.evaluateJavascript("T.options(${pageConfig()})", null)
        if (inputEnabled) {
            view.context.getSystemService(InputMethodManager::class.java)?.restartInput(view)
        } else if (view.hasFocus()) {
            hideKeyboard()
            view.clearFocus()
            view.context.getSystemService(InputMethodManager::class.java)?.restartInput(view)
        }
    }

    internal fun attach(frame: FrameLayout) {
        if (released) return
        val view = view ?: createView(frame.context)
        if (view.parent !== frame) {
            (view.parent as? ViewGroup)?.removeView(view)
            frame.addView(view, FrameLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT))
        }
    }

    internal fun detach(frame: FrameLayout) {
        val view = view ?: return
        if (view.parent === frame) frame.removeView(view)
    }

    internal fun release() {
        released = true
        main.removeCallbacksAndMessages(null)
        clearQueue()
        val view = view ?: return
        (view.parent as? ViewGroup)?.removeView(view)
        view.destroy()
        this.view = null
    }

    private fun clearQueue() {
        ops.clear()
        queuedBytes = 0
    }

    private fun enqueue(op: Op) {
        if (op is Op.Resize && op.reset) clearQueue()
        ops.add(op)
        if (posted) return
        posted = true
        main.post(::flush)
    }

    private fun flush() {
        posted = false
        val view = view ?: return
        if (!pageReady || inFlight) return
        if (busy) {
            inFlight = true
            view.evaluateJavascript("T.state()") { result -> finished(view, result) }
            return
        }
        val script = StringBuilder("T.run([")
        var budget = BATCH_BYTES
        var count = 0
        while (ops.isNotEmpty() && (count == 0 || budget > 0)) {
            val op = ops.removeFirst()
            if (count > 0) script.append(',')
            when (op) {
                is Op.Write -> {
                    val bytes = op.bytes
                    script.append("{t:'w',d:'").append(base64(bytes)).append("'}")
                    queuedBytes -= bytes.size
                    budget -= bytes.size
                }
                is Op.Resize -> {
                    script.append("{t:'r',c:").append(op.cols).append(",r:").append(op.rows)
                    if (op.reset) script.append(",x:1")
                    val checkpoint = op.checkpoint
                    if (checkpoint != null && checkpoint.isNotEmpty()) {
                        script.append(",d:'").append(base64(checkpoint)).append('\'')
                        budget -= checkpoint.size
                    }
                    script.append('}')
                }
            }
            count += 1
        }
        if (count == 0) return
        script.append("])")
        inFlight = true
        view.evaluateJavascript(script.toString()) { result -> finished(view, result) }
    }

    private fun finished(view: TerminalWebView, result: String?) {
        if (view !== this.view) return
        inFlight = false
        val parts = result?.trim('"')?.split(',')
        if (parts != null && parts.size == 3) {
            applicationCursor = parts[0] == "1"
            bracketedPaste = parts[1] == "1"
            val pending = parts[2].toLongOrNull() ?: 0L
            busy = pending > BUSY_BYTES || (pending > 0 && ops.isEmpty())
        }
        if (busy) {
            main.postDelayed(::flush, 16)
        } else if (ops.isNotEmpty()) {
            flush()
        }
    }

    private fun base64(bytes: ByteArray): String = Base64.encodeToString(bytes, Base64.NO_WRAP)

    private fun pageConfig(): String {
        val config = JSONObject()
        config.put("fontSize", fontSize.toDouble())
        config.put("theme", theme)
        config.put("cursor", if (inputEnabled) "block" else "outline")
        return config.toString()
    }

    private fun measure() {
        if (measuring || view == null) return
        measuring = true
        view?.let(::poll)
    }

    private fun poll(view: TerminalWebView) {
        if (view !== this.view || !pageReady) {
            measuring = false
            return
        }
        view.evaluateJavascript("T.cell()") { result ->
            val parts = result?.trim('"')?.split(',')
            val width = parts?.getOrNull(0)?.toFloatOrNull()
            val height = parts?.getOrNull(1)?.toFloatOrNull()
            if (width != null && height != null && width > 0f && height > 0f) {
                measuring = false
                cellWidth = width
                cellHeight = height
                updateLocalGrid()
            } else {
                main.postDelayed({ poll(view) }, 32)
            }
        }
    }

    internal fun updateLocalGrid() {
        val view = view ?: return
        if (cellWidth <= 0f || view.width <= 0 || view.height <= 0) return
        val density = view.resources.displayMetrics.density
        val cols = max(1, floor(view.width / density / cellWidth).toInt())
        val rows = max(1, floor(view.height / density / cellHeight).toInt())
        val grid = TerminalGrid(cols, rows)
        if (grid == localGrid) return
        localGrid = grid
    }

    @SuppressLint("SetJavaScriptEnabled")
    private fun createView(context: Context): TerminalWebView {
        val view = TerminalWebView(context, this)
        view.settings.apply {
            javaScriptEnabled = true
            allowFileAccess = false
            allowContentAccess = false
            setSupportZoom(false)
            textZoom = 100
            safeBrowsingEnabled = false
        }
        view.setBackgroundColor(background)
        view.overScrollMode = View.OVER_SCROLL_NEVER
        view.isVerticalScrollBarEnabled = false
        view.isHorizontalScrollBarEnabled = false
        view.inputEnabled = inputEnabled
        view.isFocusable = inputEnabled
        view.isFocusableInTouchMode = inputEnabled
        view.webViewClient = Client(context.applicationContext)
        this.view = view
        pageReady = false
        inFlight = false
        busy = false
        view.loadUrl("$TERMINAL_ORIGIN/")
        return view
    }

    private fun pageLoaded(view: TerminalWebView) {
        if (view !== this.view || pageReady) return
        pageReady = true
        view.evaluateJavascript("T.init(${pageConfig()})", null)
        measure()
        flush()
    }

    private fun rendererGone(view: WebView) {
        if (view !== this.view) {
            view.destroy()
            return
        }
        AppLog.app.notice("Terminal renderer ended")
        val frame = view.parent as? FrameLayout
        frame?.removeView(view)
        view.destroy()
        this.view = null
        pageReady = false
        cellWidth = 0f
        cellHeight = 0f
        measuring = false
        clearQueue()
        if (frame != null && !released) attach(frame)
        onNeedsReplay()
    }

    private inner class Client(private val context: Context) : WebViewClient() {
        override fun shouldOverrideUrlLoading(view: WebView, request: WebResourceRequest): Boolean = true

        override fun shouldInterceptRequest(view: WebView, request: WebResourceRequest): WebResourceResponse {
            val url = request.url
            val local = url.scheme == "https" && url.host == TERMINAL_ORIGIN.removePrefix("https://")
            val file = if (local && request.method == "GET") open(url.path) else null
            if (file == null) return WebResourceResponse("text/plain", "utf-8", 404, "Not Found", emptyMap(), null)
            return WebResourceResponse(file.first, null, 200, "OK", mapOf("Cache-Control" to "no-store"), file.second)
        }

        // openRawResource reads the bundled TTF bytes; getFont returns only a Typeface.
        @SuppressLint("ResourceType")
        private fun open(path: String?): Pair<String, InputStream>? = runCatching {
            when (path) {
                "/" -> "text/html" to TERMINAL_PAGE.byteInputStream()
                "/terminal/xterm.js" -> "text/javascript" to context.assets.open("terminal/xterm.js")
                "/terminal/xterm.css" -> "text/css" to context.assets.open("terminal/xterm.css")
                "/fonts/openmono_regular.ttf" -> "font/ttf" to context.resources.openRawResource(CoreR.font.openmono_regular)
                "/fonts/openmono_bold.ttf" -> "font/ttf" to context.resources.openRawResource(CoreR.font.openmono_bold)
                else -> null
            }
        }.getOrNull()

        override fun onPageFinished(view: WebView, url: String?) {
            if (url == "$TERMINAL_ORIGIN/") pageLoaded(view as TerminalWebView)
        }

        override fun onRenderProcessGone(view: WebView, detail: RenderProcessGoneDetail): Boolean {
            rendererGone(view)
            return true
        }
    }

    private companion object {
        const val BATCH_BYTES = 256 * 1024
        const val BUSY_BYTES = 2L * 1024 * 1024
    }
}
