package ai.opencode.feature.session

import android.annotation.SuppressLint
import android.content.Context
import android.text.InputType
import android.view.GestureDetector
import android.view.KeyCharacterMap
import android.view.KeyEvent
import android.view.MotionEvent
import android.view.inputmethod.BaseInputConnection
import android.view.inputmethod.EditorInfo
import android.view.inputmethod.InputConnection
import android.webkit.WebView

// The native input connection handles the IME instead of xterm’s hidden textarea.
@SuppressLint("ViewConstructor")
internal class TerminalWebView(context: Context, private val display: TerminalDisplay) : WebView(context) {
    var inputEnabled = false

    private val taps = GestureDetector(context, object : GestureDetector.SimpleOnGestureListener() {
        override fun onSingleTapUp(e: MotionEvent): Boolean {
            if (inputEnabled) display.onTap()
            return false
        }
    })

    override fun onCheckIsTextEditor(): Boolean = inputEnabled

    override fun onCreateInputConnection(outAttrs: EditorInfo): InputConnection? {
        if (!inputEnabled) return null
        outAttrs.inputType = InputType.TYPE_CLASS_TEXT or
            InputType.TYPE_TEXT_VARIATION_VISIBLE_PASSWORD or
            InputType.TYPE_TEXT_FLAG_NO_SUGGESTIONS
        outAttrs.imeOptions = EditorInfo.IME_ACTION_NONE or
            EditorInfo.IME_FLAG_NO_EXTRACT_UI or
            EditorInfo.IME_FLAG_NO_FULLSCREEN or
            EditorInfo.IME_FLAG_NO_ENTER_ACTION or
            EditorInfo.IME_FLAG_NO_PERSONALIZED_LEARNING
        outAttrs.initialSelStart = 0
        outAttrs.initialSelEnd = 0
        return TerminalInputConnection(this, display)
    }

    override fun dispatchKeyEvent(event: KeyEvent): Boolean {
        if (inputEnabled && handleKey(event)) return true
        return super.dispatchKeyEvent(event)
    }

    @SuppressLint("ClickableViewAccessibility")
    override fun onTouchEvent(event: MotionEvent): Boolean {
        taps.onTouchEvent(event)
        return super.onTouchEvent(event)
    }

    override fun onSizeChanged(w: Int, h: Int, oldw: Int, oldh: Int) {
        super.onSizeChanged(w, h, oldw, oldh)
        display.updateLocalGrid()
    }

    fun handleKey(event: KeyEvent): Boolean {
        if (event.isSystem) return false
        when (event.action) {
            KeyEvent.ACTION_DOWN -> {
                val text = encode(event) ?: return false
                display.input(text)
                return true
            }
            KeyEvent.ACTION_MULTIPLE -> {
                val characters = event.characters ?: return false
                display.type(characters)
                return true
            }
            KeyEvent.ACTION_UP -> return TerminalKeyEncoding.handles(event)
        }
        return false
    }

    private fun encode(event: KeyEvent): String? {
        val shift = event.isShiftPressed
        val alt = event.isAltPressed
        val key = TerminalKeyEncoding.key(event.keyCode, shift)
        if (key != null) {
            val ctrl = event.isCtrlPressed || display.takeCtrl()
            return TerminalKeyEncoding.encode(key, ctrl = ctrl, alt = alt, shift = shift, applicationCursor = display.applicationCursor)
        }
        val meta = event.metaState and (KeyEvent.META_CTRL_MASK or KeyEvent.META_ALT_MASK).inv()
        val unicode = event.getUnicodeChar(meta)
        if (unicode == 0 || unicode and KeyCharacterMap.COMBINING_ACCENT != 0) return null
        val text = String(Character.toChars(unicode))
        var out = text
        if (event.isCtrlPressed || display.ctrlLatched) {
            display.takeCtrl()
            out = TerminalKeyEncoding.control(text[0]) ?: text
        }
        return if (alt) "\u001b$out" else out
    }
}

private class TerminalInputConnection(
    private val view: TerminalWebView,
    private val display: TerminalDisplay,
) : BaseInputConnection(view, true) {
    override fun commitText(text: CharSequence?, newCursorPosition: Int): Boolean {
        super.commitText(text, newCursorPosition)
        sendEditable()
        return true
    }

    override fun finishComposingText(): Boolean {
        super.finishComposingText()
        sendEditable()
        return true
    }

    override fun deleteSurroundingText(beforeLength: Int, afterLength: Int): Boolean {
        val editable = editable
        if (editable != null && editable.isNotEmpty()) return super.deleteSurroundingText(beforeLength, afterLength)
        val text = StringBuilder()
        repeat(beforeLength) { text.append('\u007f') }
        repeat(afterLength) { text.append("\u001b[3~") }
        display.input(text.toString())
        return true
    }

    override fun sendKeyEvent(event: KeyEvent): Boolean {
        if (view.handleKey(event)) return true
        return super.sendKeyEvent(event)
    }

    private fun sendEditable() {
        val editable = editable ?: return
        val text = editable.toString()
        editable.clear()
        display.type(text)
    }
}

internal object TerminalKeyEncoding {
    fun key(keyCode: Int, shift: Boolean): TerminalKey? = when (keyCode) {
        KeyEvent.KEYCODE_ENTER, KeyEvent.KEYCODE_NUMPAD_ENTER -> TerminalKey.Enter
        KeyEvent.KEYCODE_DEL -> TerminalKey.Backspace
        KeyEvent.KEYCODE_FORWARD_DEL -> TerminalKey.Delete
        KeyEvent.KEYCODE_TAB -> if (shift) TerminalKey.ShiftTab else TerminalKey.Tab
        KeyEvent.KEYCODE_ESCAPE -> TerminalKey.Escape
        KeyEvent.KEYCODE_DPAD_UP -> TerminalKey.Up
        KeyEvent.KEYCODE_DPAD_DOWN -> TerminalKey.Down
        KeyEvent.KEYCODE_DPAD_LEFT -> TerminalKey.Left
        KeyEvent.KEYCODE_DPAD_RIGHT -> TerminalKey.Right
        KeyEvent.KEYCODE_MOVE_HOME -> TerminalKey.Home
        KeyEvent.KEYCODE_MOVE_END -> TerminalKey.End
        KeyEvent.KEYCODE_PAGE_UP -> TerminalKey.PageUp
        KeyEvent.KEYCODE_PAGE_DOWN -> TerminalKey.PageDown
        KeyEvent.KEYCODE_INSERT -> TerminalKey.Insert
        in KeyEvent.KEYCODE_F1..KeyEvent.KEYCODE_F12 -> TerminalKey.entries[TerminalKey.F1.ordinal + keyCode - KeyEvent.KEYCODE_F1]
        else -> null
    }

    fun handles(event: KeyEvent): Boolean {
        if (key(event.keyCode, event.isShiftPressed) != null) return true
        val meta = event.metaState and (KeyEvent.META_CTRL_MASK or KeyEvent.META_ALT_MASK).inv()
        return event.getUnicodeChar(meta) != 0
    }

    fun encode(
        key: TerminalKey,
        ctrl: Boolean = false,
        alt: Boolean = false,
        shift: Boolean = false,
        applicationCursor: Boolean = false,
    ): String {
        var modifier = 1
        if (shift) modifier += 1
        if (alt) modifier += 2
        if (ctrl) modifier += 4
        val escape = if (alt) "\u001b" else ""
        return when (key) {
            TerminalKey.Enter -> escape + "\r"
            TerminalKey.Backspace -> escape + if (ctrl) "\u0008" else "\u007f"
            TerminalKey.Tab -> escape + "\t"
            TerminalKey.ShiftTab -> "\u001b[Z"
            TerminalKey.Escape -> escape + "\u001b"
            TerminalKey.Up -> cursor('A', modifier, applicationCursor)
            TerminalKey.Down -> cursor('B', modifier, applicationCursor)
            TerminalKey.Right -> cursor('C', modifier, applicationCursor)
            TerminalKey.Left -> cursor('D', modifier, applicationCursor)
            TerminalKey.Home -> cursor('H', modifier, applicationCursor)
            TerminalKey.End -> cursor('F', modifier, applicationCursor)
            TerminalKey.Insert -> tilde(2, modifier)
            TerminalKey.Delete -> tilde(3, modifier)
            TerminalKey.PageUp -> tilde(5, modifier)
            TerminalKey.PageDown -> tilde(6, modifier)
            TerminalKey.F1 -> function('P', modifier)
            TerminalKey.F2 -> function('Q', modifier)
            TerminalKey.F3 -> function('R', modifier)
            TerminalKey.F4 -> function('S', modifier)
            TerminalKey.F5 -> tilde(15, modifier)
            TerminalKey.F6 -> tilde(17, modifier)
            TerminalKey.F7 -> tilde(18, modifier)
            TerminalKey.F8 -> tilde(19, modifier)
            TerminalKey.F9 -> tilde(20, modifier)
            TerminalKey.F10 -> tilde(21, modifier)
            TerminalKey.F11 -> tilde(23, modifier)
            TerminalKey.F12 -> tilde(24, modifier)
        }
    }

    fun control(char: Char): String? {
        val code = when (char) {
            in 'a'..'z' -> char.code - 'a'.code + 1
            in 'A'..'Z' -> char.code - 'A'.code + 1
            '@', ' ', '2' -> 0
            '[', '3' -> 27
            '\\', '4' -> 28
            ']', '5' -> 29
            '^', '6' -> 30
            '_', '/', '7', '-' -> 31
            '8', '?' -> 127
            else -> return null
        }
        return code.toChar().toString()
    }

    private fun cursor(final: Char, modifier: Int, applicationCursor: Boolean): String = when {
        modifier > 1 -> "\u001b[1;$modifier$final"
        applicationCursor -> "\u001bO$final"
        else -> "\u001b[$final"
    }

    private fun tilde(number: Int, modifier: Int): String =
        if (modifier > 1) "\u001b[$number;$modifier~" else "\u001b[$number~"

    private fun function(final: Char, modifier: Int): String =
        if (modifier > 1) "\u001b[1;$modifier$final" else "\u001bO$final"
}
