package ai.opencode.feature.composer

import ai.opencode.core.ui.OpenCodeShape
import ai.opencode.core.ui.OpenCodeSurfaces
import ai.opencode.core.ui.openCodeHairline
import ai.opencode.feature.media.DiffPreview
import ai.opencode.feature.media.DiffPreviewLines
import ai.opencode.core.ui.OpenCodeTextStyles
import ai.opencode.core.ui.OpenCodeTheme
import ai.opencode.server.model.OpenCodeJSONValue
import ai.opencode.server.model.OpenCodePermissionRequest
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.RowScope
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.FilledTonalButton
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.remember
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.text.AnnotatedString
import androidx.compose.ui.text.SpanStyle
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.buildAnnotatedString
import androidx.compose.ui.text.font.FontWeight
import ai.opencode.core.ui.OpenCodeFonts
import androidx.compose.ui.text.style.TextDirection
import androidx.compose.ui.text.withStyle
import androidx.compose.ui.unit.dp

/**
 * A permission in a line or two: its command flattened onto one line, the file it edits (with `+N
 * −M`), or what it reaches.
 */
data class PermissionSummary(val text: String, val isCode: Boolean) {
    companion object {
        operator fun invoke(permission: OpenCodePermissionRequest, command: String?): PermissionSummary {
            val preview = permission.filePreview
            if (preview != null) {
                val (file, patch) = preview
                val lines = patch.split("\n")
                val added = lines.count { it.startsWith("+") && !it.startsWith("+++") }
                val removed = lines.count { it.startsWith("-") && !it.startsWith("---") }
                return PermissionSummary("${lastPathComponent(file)}  +$added −$removed", isCode = false)
            }
            val limits = ToolArgumentLimits.Summary
            val arguments = permission.toolArguments(command, limits)
            if (arguments != null) return PermissionSummary(arguments.lines.joinToString(limits.separator), isCode = true)
            if (command != null) return PermissionSummary(flattened(command), isCode = true)
            return PermissionSummary(flattened(permission.resources.joinToString(" ")), isCode = permission.resources.isNotEmpty())
        }

        /** Every Unicode whitespace, newlines included. */
        fun flattened(text: String): String = buildString {
            var pending = false
            for (char in text) {
                if (char.isWhitespace()) {
                    pending = isNotEmpty()
                } else {
                    if (pending) append(' ')
                    pending = false
                    append(char)
                }
            }
        }
    }
}

internal enum class ToolArgumentLimits(val keys: Int, val key: Int, val value: Int, val total: Int, val separator: String) {
    Preview(keys = 50, key = 100, value = 4_000, total = 16_000, separator = "\n"),
    Summary(keys = 8, key = 24, value = 40, total = 240, separator = ", "),
}

internal data class ToolArgument(val key: String, val value: String) {
    val text: String get() = "$key: $value"
}

internal data class ToolArguments(
    val command: String?,
    val resources: List<String>,
    val arguments: List<ToolArgument>,
    val hidden: Int,
) {
    val hiddenMarker: String? get() = if (hidden > 0) "$ELLIPSIS +$hidden" else null

    val lines: List<String> get() = listOfNotNull(command) + resources + arguments.map { it.text } + listOfNotNull(hiddenMarker)
}

private const val ELLIPSIS = "…"
private const val MARKER_ROOM = 16
private const val PROMPT_ROOM = 2

internal fun OpenCodePermissionRequest.toolArguments(
    command: String? = null,
    limits: ToolArgumentLimits = ToolArgumentLimits.Preview,
): ToolArguments? {
    val input = metadata?.get("input")?.obj
    if (input.isNullOrEmpty()) return null
    val stated = command != null && input["command"]?.string == command
    if (stated && input.size == 1) return null

    val gap = limits.separator.length
    var room = limits.total - MARKER_ROOM - PROMPT_ROOM * 2
    val unstated = if (command != null && !stated) singleLine(command, limits.value).text else null
    if (unstated != null) room -= unstated.length + gap

    val keys = input.keys.sorted().let { sorted -> if (stated) listOf("command") + (sorted - "command") else sorted }.take(limits.keys)

    fun fill(available: Int): List<Pair<ToolArgument, OpenCodeJSONValue?>> {
        val filled = ArrayList<Pair<ToolArgument, OpenCodeJSONValue?>>()
        var left = available
        for (key in keys) {
            val raw = input.getValue(key)
            val value = singleLine(raw, limits.value)
            val argument = ToolArgument(singleLine(key, limits.key).text, value.text)
            left -= argument.text.length + gap
            if (left < 0) break
            filled += argument to raw.takeUnless { value.truncated }
        }
        return filled
    }

    val candidates = resources.filterTo(LinkedHashSet()) { it.isNotBlank() && it != "*" && it != command }
    val share = limits.total / 4
    val resourceLimit = minOf(limits.value, share - gap)
    var filled = fill(if (candidates.isEmpty()) room else room - share)
    val shown = ArrayList<String>()
    var hidden = 0
    if (candidates.isNotEmpty()) {
        for ((_, raw) in filled) raw?.scalars()?.forEach(candidates::remove)
        val shownRaw = ArrayList<Pair<String, String>>()
        var left = share
        for (resource in candidates) {
            val line = if (hidden == 0) singleLine(resource, resourceLimit).text else null
            if (line == null || line.length + gap > left) {
                hidden++
            } else {
                shownRaw += resource to line
                left -= line.length + gap
            }
        }
        room -= share - left
        val firstCount = filled.size
        filled = fill(room)
        if (filled.size > firstCount && shownRaw.isNotEmpty()) {
            val newlyCovered = HashSet<String>()
            for (index in firstCount until filled.size) filled[index].second?.scalars()?.let(newlyCovered::addAll)
            for ((raw, line) in shownRaw) if (raw !in newlyCovered) shown += line
        } else {
            for ((_, line) in shownRaw) shown += line
        }
    }
    hidden += input.size - filled.size
    return ToolArguments(unstated, shown, filled.map { it.first }, hidden)
}

private fun OpenCodeJSONValue.scalars(): List<String> = when (this) {
    is OpenCodeJSONValue.Array -> values.filter { it !is OpenCodeJSONValue.Array && it !is OpenCodeJSONValue.Object }.map { it.string ?: it.compactText }
    is OpenCodeJSONValue.Object -> emptyList()
    else -> listOf(string ?: compactText)
}

private class Bounded(val text: String, val truncated: Boolean)

private fun singleLine(text: String, limit: Int): Bounded = SingleLine(limit).apply { text(text, json = false) }.result()

private fun singleLine(value: OpenCodeJSONValue, limit: Int): Bounded =
    SingleLine(limit).apply { if (value is OpenCodeJSONValue.Str) text(value.value, json = false) else json(value) }.result()

private class SingleLine(private val limit: Int) {
    private val out = StringBuilder()
    private var keep = 0
    private var full = false

    fun result() = if (full) Bounded(out.substring(0, keep) + ELLIPSIS, true) else Bounded(out.toString(), false)

    private fun token(text: CharSequence, start: Int = 0, end: Int = text.length) {
        if (full) return
        if (out.length + (end - start) > limit) {
            full = true
            return
        }
        out.append(text, start, end)
        if (out.length < limit) keep = out.length
    }

    fun text(raw: String, json: Boolean) {
        var index = 0
        while (index < raw.length && !full) {
            val point = raw.codePointAt(index)
            val next = index + Character.charCount(point)
            val escaped = escape(point, json)
            if (escaped != null) token(escaped) else token(raw, index, next)
            index = next
        }
    }

    fun json(value: OpenCodeJSONValue, depth: Int = 0) {
        if (full) return
        when (value) {
            is OpenCodeJSONValue.Str -> quoted(value.value)
            is OpenCodeJSONValue.Array -> {
                if (depth >= 8) { token(ELLIPSIS); return }
                token("[")
                value.values.forEachIndexed { index, item ->
                    if (full) return
                    if (index > 0) token(",")
                    json(item, depth + 1)
                }
                token("]")
            }
            is OpenCodeJSONValue.Object -> {
                if (depth >= 8) { token(ELLIPSIS); return }
                token("{")
                if (full) return
                value.values.entries.sortedBy { it.key }.forEachIndexed { index, (key, item) ->
                    if (full) return
                    if (index > 0) token(",")
                    quoted(key)
                    token(":")
                    json(item, depth + 1)
                }
                token("}")
            }
            else -> text(value.compactText, json = false)
        }
    }

    private fun quoted(raw: String) {
        token("\"")
        text(raw, json = true)
        token("\"")
    }
}

private fun escape(point: Int, json: Boolean): String? = when (point) {
    '\n'.code -> "\\n"
    '\r'.code -> "\\r"
    '\t'.code -> "\\t"
    '"'.code -> if (json) "\\\"" else null
    '\\'.code -> if (json) "\\\\" else null
    0x200C, 0x200D -> null
    else -> when (Character.getType(point).toByte()) {
        Character.CONTROL, Character.FORMAT, Character.LINE_SEPARATOR, Character.PARAGRAPH_SEPARATOR, Character.SURROGATE -> {
            val hex = point.toString(16)
            if (point > 0xFFFF) "\\u{$hex}" else "\\u" + hex.padStart(4, '0')
        }
        else -> null
    }
}

/** `NSString.lastPathComponent`. */
internal fun lastPathComponent(path: String): String {
    val trimmed = path.trimEnd('/')
    if (trimmed.isEmpty()) return if (path.isEmpty()) "" else "/"
    return trimmed.substringAfterLast('/')
}

/** The permission actions' sizes. */
object RequestTunables {
    /** `requests.permission.labelHeight`: the action label's height (20…44); with the button's padding, a 48 dp target. */
    val labelHeight = 30.dp
    /** `requests.permission.buttonRadius`: the actions' corner radius (6…24), the card's family rather than a capsule. */
    val buttonRadius = 8.dp
}

/**
 * Transcript fonts and corner the request panel borrows (the transcript module sits beside this
 * one).
 */
internal object RequestTranscriptMetrics {
    /** `TranscriptMetrics.toolFont`: footnote, monospaced. */
    val toolFont: TextStyle get() = OpenCodeTextStyles.footnote.copy(fontFamily = OpenCodeFonts.monospace, textDirection = TextDirection.Ltr)
    /** `TranscriptMetrics.codeFont`: subheadline, monospaced. */
    val codeFont: TextStyle get() = OpenCodeTextStyles.subheadline.copy(fontFamily = OpenCodeFonts.monospace, textDirection = TextDirection.Ltr)
    /** `TranscriptMetrics.controlCornerRadius`. */
    val controlCornerRadius = 6.dp
}

/**
 * A permission action: normal height, its corners [RequestTunables.buttonRadius]. Primary is the
 * accent fill (Always Allow), secondary the desktop's neutral hairline one (Allow Once).
 */
@Composable
internal fun RequestPermissionButton(
    primary: Boolean,
    onClick: () -> Unit,
    modifier: Modifier = Modifier,
    enabled: Boolean = true,
    content: @Composable RowScope.() -> Unit,
) {
    val shape = OpenCodeShape.control
    val padding = PaddingValues(horizontal = 16.dp, vertical = 9.dp)
    val sized = modifier.heightIn(min = RequestTunables.labelHeight + 18.dp)
    if (primary) {
        val colors = OpenCodeTheme.colors
        Button(
            onClick, sized, enabled, shape = shape,
            colors = ButtonDefaults.buttonColors(
                containerColor = colors.sendButtonBackground,
                contentColor = colors.sendButtonForeground,
            ),
            contentPadding = padding, content = content,
        )
    } else {
        // The desktop's neutral button: a light neutral fill and a hairline.
        FilledTonalButton(
            onClick, sized, enabled, shape = shape,
            colors = ButtonDefaults.filledTonalButtonColors(containerColor = OpenCodeSurfaces.neutralFill, contentColor = OpenCodeTheme.colors.text),
            border = OpenCodeSurfaces.border,
            contentPadding = padding, content = content,
        )
    }
}

/** What a permission would do: the file and its diff, the tool arguments, or the command. */
@Composable
fun PermissionPreview(permission: OpenCodePermissionRequest, command: String?, modifier: Modifier = Modifier) {
    val colors = OpenCodeTheme.colors
    val preview = permission.filePreview
    val arguments = remember(permission.metadata, permission.resources, command, preview == null) {
        if (preview == null) permission.toolArguments(command) else null
    }
    Column(modifier.padding(vertical = 4.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
        when {
            preview != null -> {
                if (preview.first != lastPathComponent(preview.first)) {
                    SelectionContainer {
                        Text(
                            preview.first,
                            style = RequestTranscriptMetrics.codeFont,
                            color = colors.secondaryText,
                            modifier = Modifier.padding(horizontal = RequestDockMetrics.edge),
                        )
                    }
                }
                // The desktop diff block: a hairline ring around the lines.
                val shape = RoundedCornerShape(RequestTranscriptMetrics.controlCornerRadius)
                DiffPreview(
                    remember(preview.second) { DiffPreviewLines.lines(preview.second) },
                    Modifier.padding(horizontal = RequestDockMetrics.edge).clip(shape).openCodeHairline(shape),
                )
            }
            arguments != null -> PermissionCodeBox(
                remember(arguments, colors.secondaryText) { arguments.styled(colors.secondaryText) },
            )
            command != null -> PermissionCodeBox(command)
            permission.resources.isNotEmpty() -> PermissionCodeBox(permission.resources.joinToString("\n"))
        }
    }
}

private fun ToolArguments.styled(keyColor: Color): AnnotatedString = buildAnnotatedString {
    val keyStyle = SpanStyle(color = keyColor, fontWeight = FontWeight.SemiBold)
    fun line() {
        if (length > 0) append('\n')
    }
    command?.let { line(); append(it) }
    resources.forEach { line(); append(it) }
    arguments.forEach { argument ->
        line()
        withStyle(keyStyle) { append("${argument.key}:") }
        append(' ')
        append(argument.value)
    }
    hiddenMarker?.let { marker ->
        line()
        withStyle(keyStyle) { append(marker) }
    }
}
