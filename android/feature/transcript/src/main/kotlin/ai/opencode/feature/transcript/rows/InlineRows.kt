package ai.opencode.feature.transcript.rows

import ai.opencode.core.sharing.TranscriptVerbosity
import ai.opencode.core.strings.localized
import ai.opencode.core.strings.localizedPlural
import ai.opencode.feature.transcript.R
import ai.opencode.server.model.OpenCodeJSONValue
import ai.opencode.server.model.OpenCodeQuestion
import ai.opencode.server.model.OpenCodeToolCall
import ai.opencode.server.model.OpenCodeTranscriptItem
import ai.opencode.server.model.TranscriptNoticeKind
import ai.opencode.server.model.nonEmpty
import androidx.compose.runtime.Immutable

/**
 * What a Used N group shows: one row per tool in a band, with consecutive reads merged into one row
 * and notices kept where they arrived. Pure, so the merging and labels stay apart from the views.
 */
@Immutable
data class InlineToolRow(
    /** The first member's transcript item ID: it keys the row's disclosure. */
    val id: String,
    val memberIDs: List<String>,
    val kind: Kind,
) {
    sealed interface Kind {
        data class Tool(val call: OpenCodeToolCall) : Kind
        /** Consecutive settled reads: “Read .config, README.md, …”. */
        data class Reads(val calls: List<OpenCodeToolCall>) : Kind
        data class Notice(val text: String, val isError: Boolean) : Kind
        data class Thought(val text: String, val inProgress: Boolean = false) : Kind
    }

    val name: String
        get() = when (kind) {
            is Kind.Tool -> when (kind.call.name) {
                "llm" -> OpenCodeToolCall.displayName("model")
                // The desktop's name for a script it shows as one row.
                "execute" -> localized(R.string.transcript_tool_script)
                // The desktop's "Called browse.wait_for": the tool's own name follows, in [calledTool].
                else -> if ('.' in kind.call.name) localized(R.string.transcript_tool_called) else kind.call.displayName
            }
            is Kind.Reads -> localized(R.string.transcript_tool_read)
            is Kind.Notice -> TranscriptNoticeKind.headingOfNotice(kind.text)
            is Kind.Thought -> localized(if (kind.inProgress) R.string.transcript_thinking else R.string.transcript_thought)
        }

    /** A connected tool's name as the script called it ("browse.wait_for"), shown as a chip. */
    val calledTool: String?
        get() = (kind as? Kind.Tool)?.call?.name?.takeIf { '.' in it }

    val detail: String?
        get() {
            val raw = when (kind) {
                is Kind.Tool -> detail(kind.call)
                is Kind.Reads -> kind.calls.mapNotNull(::detail).joinToString(", ").nonEmpty
                is Kind.Notice -> kind.text.split(" · ").drop(1).joinToString(" · ").nonEmpty
                is Kind.Thought -> if (kind.inProgress) summaryTitle(kind.text) else thoughtTitle(kind.text)
            } ?: return null
            if (raw.length <= DETAIL_LIMIT) return raw
            return raw.take(DETAIL_LIMIT - 1) + "…"
        }

    /** Only commands are mono. */
    val detailIsCommand: Boolean get() = (kind as? Kind.Tool)?.call?.isShell == true

    val isFailed: Boolean
        get() = when (kind) {
            is Kind.Tool -> kind.call.status == OpenCodeToolCall.Status.Error && kind.call.errorType != "aborted" && kind.call.decline == null
            is Kind.Reads, is Kind.Thought -> false
            is Kind.Notice -> kind.isError
        }

    val isRunning: Boolean
        get() = when (kind) {
            is Kind.Tool -> kind.call.status == OpenCodeToolCall.Status.Running || kind.call.status == OpenCodeToolCall.Status.Streaming
            is Kind.Thought -> kind.inProgress
            is Kind.Reads -> kind.calls.any { it.status != OpenCodeToolCall.Status.Completed }
            is Kind.Notice -> false
        }

    val isDenied: Boolean get() = (kind as? Kind.Tool)?.call?.decline != null

    /** How many times in a row a Code Mode script made this call, when more than once. */
    val repeatCount: Int?
        get() = ((kind as? Kind.Tool)?.call?.metadata?.get(REPEAT_COUNT) as? OpenCodeJSONValue.Number)?.value?.toInt()

    /** Whether the row starts with its detail open at [verbosity]: shell output, file changes and thoughts at High. */
    fun startsOpen(verbosity: TranscriptVerbosity): Boolean {
        if (verbosity != TranscriptVerbosity.High) return false
        return when (kind) {
            is Kind.Tool -> {
                val call = kind.call
                if (call.isShell) call.output.isNotEmpty() || call.error != null
                else call.isEdit && (call.fileChanges.any { it.patch != null } || call.input.obj?.get("oldString") != null || call.name == "write" || call.error != null)
            }
            is Kind.Thought -> true
            is Kind.Reads, is Kind.Notice -> false
        }
    }

    companion object {
        internal const val REPEAT_COUNT = "repeatCount"

        private const val FLATTEN_LIMIT = 10
        private const val DETAIL_LIMIT = 1_000

        /**
         * A Code Mode script as the tools it called. An edit that changed a file becomes that file's
         * Edit where the call was, and changes no call accounts for follow the calls. A script still
         * being written, with no calls, or with more than [FLATTEN_LIMIT] different ones stays one
         * Execute item.
         */
        fun flattened(items: List<OpenCodeTranscriptItem>): List<OpenCodeTranscriptItem> {
            val result = mutableListOf<OpenCodeTranscriptItem>()
            for (item in items) {
                val script = (item as? OpenCodeTranscriptItem.Tool)?.call
                val calls = if (script == null) emptyList() else scriptCalls(script)
                if (script == null || calls.isEmpty()) {
                    result += item
                    continue
                }
                val failed = script.status == OpenCodeToolCall.Status.Error || script.metadata["error"] == OpenCodeJSONValue.Bool(true)
                val error = if (failed && script.errorType != "aborted") (script.error ?: script.output.joinToString("\n")).trim().nonEmpty else null
                val owner = calls.indexOfLast { it.errorType != "aborted" }.takeIf { calls.getOrNull(it)?.status == OpenCodeToolCall.Status.Error }
                // What the script threw leads its calls, as on the desktop.
                if (error != null && owner == null) {
                    val thrown = script.inner("execute", OpenCodeToolCall.Status.Error, OpenCodeJSONValue.Object(emptyMap())).copy(error = error)
                    result += OpenCodeTranscriptItem.Tool("${item.id}:error", thrown)
                }
                val files = script.fileChanges
                val placed = BooleanArray(files.size)
                for ((index, call) in calls.withIndex()) {
                    val id = "${item.id}:call:$index"
                    if (files.isNotEmpty() && call.isEdit && call.status == OpenCodeToolCall.Status.Completed) {
                        val match = files.indices.firstOrNull { !placed[it] && samePath(files[it].path, call.inputPath) } ?: continue
                        placed[match] = true
                        result += OpenCodeTranscriptItem.Tool(id, script.change(files[match]))
                        continue
                    }
                    val shown = if (index == owner && error != null) call.copy(error = error) else call
                    result += OpenCodeTranscriptItem.Tool(id, shown)
                }
                for ((index, file) in files.withIndex()) {
                    if (!placed[index]) result += OpenCodeTranscriptItem.Tool("${item.id}:file:$index", script.change(file))
                }
            }
            return result
        }

        private fun OpenCodeToolCall.change(file: OpenCodeToolCall.FileChange): OpenCodeToolCall =
            inner(
                "edit",
                OpenCodeToolCall.Status.Completed,
                OpenCodeJSONValue.Object(mapOf("path" to OpenCodeJSONValue.Str(file.path))),
                mapOf("files" to OpenCodeJSONValue.Array(listOf(OpenCodeJSONValue.Object(listOfNotNull(
                    "file" to OpenCodeJSONValue.Str(file.path),
                    file.patch?.let { "patch" to OpenCodeJSONValue.Str(it) },
                ).toMap())))),
            )

        private fun samePath(file: String, input: String?): Boolean =
            input != null && (file == input || file.endsWith("/$input") || input.endsWith("/$file"))

        private fun scriptCalls(script: OpenCodeToolCall): List<OpenCodeToolCall> {
            if (script.name != "execute" || script.status == OpenCodeToolCall.Status.Streaming || script.decline != null) return emptyList()
            val values = (script.metadata["toolCalls"] as? OpenCodeJSONValue.Array)?.values ?: return emptyList()
            val calls = mutableListOf<OpenCodeToolCall>()
            var repeats = 1
            for (value in values) {
                val row = value.obj ?: continue
                val tool = row["tool"]?.string?.nonEmpty ?: continue
                val raw = row["status"]?.string
                val status = when (raw) {
                    "completed" -> OpenCodeToolCall.Status.Completed
                    "running" -> OpenCodeToolCall.Status.Running
                    "error", "interrupted" -> OpenCodeToolCall.Status.Error
                    else -> continue
                }
                val (name, args) = normalized(tool, row["input"]?.obj.orEmpty())
                val input = OpenCodeJSONValue.Object(args)
                val metadata = row["metadata"]?.obj
                val last = calls.lastOrNull()
                val interrupted = raw == "interrupted"
                var call = script.inner(name, status, input, metadata.orEmpty())
                if (interrupted) {
                    call = call.copy(errorType = "aborted", error = localized(ai.opencode.server.R.string.server_run_error_aborted))
                } else if (status == OpenCodeToolCall.Status.Error) {
                    call = call.copy(error = localized(R.string.transcript_tool_failed))
                }
                if (last != null && last.name == name && last.input == input) {
                    repeats += 1
                    if (last.status == OpenCodeToolCall.Status.Running || interrupted) call = last
                    calls[calls.lastIndex] = call.copy(metadata = (metadata ?: last.metadata) + (REPEAT_COUNT to OpenCodeJSONValue.Number(repeats.toDouble())))
                    continue
                }
                if (calls.size == FLATTEN_LIMIT) return emptyList()
                repeats = 1
                calls += call
            }
            return calls
        }

        /** Normalize before comparing repeats, as in Rune's opencode-kit model/tool/codemode.rs. */
        internal fun normalized(tool: String, input: Map<String, OpenCodeJSONValue>): Pair<String, Map<String, OpenCodeJSONValue>> =
            when (tool) {
                "Bun" -> when (val method = input["method"]?.string) {
                    "file" -> "read" to input.filterKeys { it == "path" }
                    "write" -> "write" to input.filterKeys { it == "path" }
                    "Glob", "glob" -> "glob" to (input["pattern"] ?: input["path"])?.let { mapOf("pattern" to it) }.orEmpty()
                    null -> tool to input
                    else -> "Bun.$method" to input
                }
                "fetch" -> "webfetch" to input.filterKeys { it == "url" || it == "method" }
                "agent" -> {
                    val title = input["label"]?.string?.trim()?.nonEmpty ?: input["prompt"]?.string?.trim()?.nonEmpty?.lineSequence()?.first()
                    "subagent" to if (title == null) input else input + ("description" to OpenCodeJSONValue.Str(title))
                }
                "bash" -> "shell" to input
                "task" -> "subagent" to input
                "apply_patch", "multiedit" -> "patch" to input
                else -> tool to input
            }

        private fun OpenCodeToolCall.inner(
            name: String,
            status: OpenCodeToolCall.Status,
            input: OpenCodeJSONValue,
            metadata: Map<String, OpenCodeJSONValue> = emptyMap(),
        ) = copy(name = name, status = status, input = input, output = emptyList(), error = null, errorType = null, metadata = metadata, images = null, videos = null)

        /**
         * The group's rows in order. Back-to-back reads merge, so only a failed read keeps its
         * own row.
         */
        fun rows(items: List<OpenCodeTranscriptItem>): List<InlineToolRow> {
            val rows = mutableListOf<InlineToolRow>()
            for (item in items) {
                when (item) {
                    is OpenCodeTranscriptItem.Tool -> {
                        val call = item.call
                        val last = rows.lastOrNull()
                        if (isMergeableRead(call) && last != null) {
                            val kind = last.kind
                            if (kind is Kind.Reads) {
                                rows[rows.lastIndex] = last.copy(kind = Kind.Reads(kind.calls + call), memberIDs = last.memberIDs + item.id)
                                continue
                            }
                            if (kind is Kind.Tool && isMergeableRead(kind.call)) {
                                rows[rows.lastIndex] = last.copy(kind = Kind.Reads(listOf(kind.call, call)), memberIDs = last.memberIDs + item.id)
                                continue
                            }
                        }
                        rows += InlineToolRow(item.id, listOf(item.id), Kind.Tool(call))
                    }
                    is OpenCodeTranscriptItem.Notice ->
                        rows += InlineToolRow(item.id, listOf(item.id), Kind.Notice(item.text, item.isError))
                    is OpenCodeTranscriptItem.Reasoning ->
                        rows += InlineToolRow(item.id, listOf(item.id), Kind.Thought(item.text, item.inProgress))
                    else -> continue
                }
            }
            return rows
        }

        /** A reasoning summary's leading `**Title**` line, or the thought's first line. */
        fun thoughtTitle(text: String): String? = summaryTitle(text) ?: text.lineSequence().firstOrNull()?.trim()?.nonEmpty

        /** The thought without the summary title its row already shows, and nothing while that title is arriving. */
        fun thoughtBody(text: String, inProgress: Boolean = false): String {
            if (inProgress && text.startsWith("**") && '\n' !in text) return ""
            if (summaryTitle(text) == null) return text
            return text.substringAfter('\n', "").trim().ifEmpty { text }
        }

        private fun summaryTitle(text: String): String? {
            val line = text.lineSequence().firstOrNull()?.trim() ?: return null
            if (!line.startsWith("**") || !line.endsWith("**") || line.length <= 4) return null
            val title = line.substring(2, line.length - 2).trim()
            return if (title.isEmpty() || title.contains("**")) null else title
        }

        private fun isMergeableRead(call: OpenCodeToolCall): Boolean =
            call.name == "read" && REPEAT_COUNT !in call.metadata && call.status != OpenCodeToolCall.Status.Error

        /**
         * A row's one-line detail. Code Mode's `execute` names the tools its script called (or the
         * catalog search it ran), never its code; a skill names the skill.
         */
        fun detail(call: OpenCodeToolCall): String? {
            val input = call.input.obj
            fun string(key: String): String? = input?.get(key)?.string?.trim()?.nonEmpty
            return when (call.name) {
                "execute" -> {
                    val calls = (call.metadata["toolCalls"] as? OpenCodeJSONValue.Array)?.values
                    if (!calls.isNullOrEmpty()) return scriptSummary(calls)
                    // The row for what a script threw says what it was.
                    val code = string("code") ?: return call.error?.lineSequence()?.firstOrNull()?.trim()?.nonEmpty
                    val tools = OpenCodeToolCall.calledTools(code)
                    if (tools.isNotEmpty()) return tools.joinToString(", ")
                    val lookup = catalogSearch(code) ?: return null
                    if (lookup.contains(" ")) localized(R.string.transcript_tool_search_quoted, lookup) else localized(R.string.transcript_tool_search, lookup)
                }
                "search" -> string("namespace") ?: string("query")
                "llm" -> string("label") ?: string("model") ?: string("prompt")?.lineSequence()?.first()
                "skill" -> string("id") ?: string("name") ?: call.metadata["name"]?.string?.nonEmpty
                else -> {
                    if ('.' !in call.name || input.isNullOrEmpty()) return call.subtitle
                    input.keys.sorted().joinToString(", ", limit = 3, truncated = "…") { key ->
                        when (val value = input.getValue(key)) {
                            is OpenCodeJSONValue.Object, is OpenCodeJSONValue.Array -> "$key: …"
                            else -> "$key: ${value.displayText.lineSequence().first().take(60)}"
                        }
                    }
                }
            }
        }

        /**
         * What a script's recorded calls did, in the desktop's words (`format_script_counts`):
         * “12 reads, 3 commands, figma”, or “24 calls” when none is a kind it counts.
         */
        private fun scriptSummary(rows: List<OpenCodeJSONValue>): String? {
            var total = 0
            var reads = 0
            var searches = 0
            var commands = 0
            var modelCalls = 0
            var subagents = 0
            var edits = 0
            val namespaces = LinkedHashSet<String>()
            for (value in rows) {
                val tool = value.obj?.get("tool")?.string?.nonEmpty ?: continue
                total += 1
                val (name, _) = normalized(tool, value.obj?.get("input")?.obj.orEmpty())
                when (name) {
                    "read" -> reads += 1
                    "glob", "grep", "list", "search", "codemode_search" -> searches += 1
                    "shell" -> commands += 1
                    "llm" -> modelCalls += 1
                    "subagent" -> subagents += 1
                    "edit", "write", "patch" -> edits += 1
                    else -> if ('.' in name) namespaces += name.substringBefore('.')
                }
            }
            if (total == 0) return null
            fun count(plural: Int, n: Int): String? = if (n > 0) localizedPlural(plural, n, n) else null
            val parts = listOfNotNull(
                count(R.plurals.transcript_activity_reads, reads),
                count(R.plurals.transcript_activity_searches, searches),
                count(R.plurals.transcript_activity_commands, commands),
                count(R.plurals.transcript_activity_model_calls, modelCalls),
                count(R.plurals.transcript_activity_subagents, subagents),
                count(R.plurals.transcript_activity_edited_files, edits),
            ) + namespaces
            if (parts.isEmpty()) return localizedPlural(R.plurals.transcript_tool_script_calls, total, total)
            return parts.joinToString(", ")
        }

        private val SEARCH_CALL = Regex("""\bsearch\s*\(\s*\{([^}]*)\}""")

        /** What a Code Mode `search({ namespace, query })` looked up: the namespace when it names one, else the query. */
        fun catalogSearch(code: String): String? {
            val arguments = SEARCH_CALL.find(code)?.groupValues?.get(1) ?: return null
            fun value(key: String): String? {
                val found = Regex("""\b$key\s*:\s*["'`]([^"'`]+)["'`]""").find(arguments) ?: return null
                return found.groupValues[1].trim().nonEmpty
            }
            return value("namespace") ?: value("query")
        }
    }
}

/**
 * The collapsed Used N header: “Used 12 tools”, or “Used 12 tools · 1 failed” in red when a call
 * failed.
 */
@Immutable
data class InlineToolGroupHeader(
    val title: String,
    val failed: Int,
    /** The existing quiet cue: failed notices, or Denied. */
    val cue: String?,
    /** A lone thought's title. */
    val detail: String? = null,
    val isRunning: Boolean = false,
) {
    val spoken: String
        get() {
            var spoken = title
            if (detail != null) spoken = localized(R.string.transcript_spoken_pair, spoken, detail)
            if (failed > 0) spoken = localized(R.string.transcript_spoken_pair, spoken, localized(R.string.transcript_tool_group_failed_count, failed))
            if (cue != null) spoken = localized(R.string.transcript_spoken_pair, spoken, cue)
            return spoken
        }

    companion object {
        operator fun invoke(items: List<OpenCodeTranscriptItem>): InlineToolGroupHeader {
            if (items.singleOrNull() is OpenCodeTranscriptItem.Reasoning) {
                val row = InlineToolRow.rows(items)[0]
                return InlineToolGroupHeader(row.name, 0, null, row.detail, row.isRunning)
            }
            val (label, cue) = ToolGroupLabel.of(items)
            val failed = items.count { item ->
                val call = (item as? OpenCodeTranscriptItem.Tool)?.call ?: return@count false
                call.status == OpenCodeToolCall.Status.Error && call.errorType != "aborted" && call.decline == null
            }
            return InlineToolGroupHeader(label, failed, cue)
        }
    }
}

object ToolGroupLabel {
    /** A narrow space on each side of a name the header draws as a chip. */
    const val CHIP_EDGE = '\u202F'

    /**
     * The collapsed row's label and quiet cue. With tools, what they did ([activity]); a lone notice says
     * what it was (“Shell finished”), several of one kind are counted (“2 subagents finished”),
     * and any other notices are Updates.
     */
    fun of(tools: List<OpenCodeTranscriptItem>): Pair<String, String?> {
        val toolCount = tools.count { it is OpenCodeTranscriptItem.Tool }
        val thoughtCount = tools.count { it is OpenCodeTranscriptItem.Reasoning }
        if (toolCount == 0 && thoughtCount > 0) {
            return localizedPlural(R.plurals.transcript_thought_count, thoughtCount, thoughtCount) to failedNotices(tools)
        }
        if (toolCount == 0) {
            val notices = tools.filterIsInstance<OpenCodeTranscriptItem.Notice>()
                .map { TranscriptNoticeKind.headingOfNotice(it.text) to it.kind }
            // The label already says what failed.
            if (notices.size == 1) return notices[0].first to null
            val kind = notices.firstOrNull()?.second
            if (kind != null && notices.all { it.second == kind }) return kind.count(notices.size) to null
            return localized(R.string.transcript_tool_group_updates) to failedNotices(tools)
        }
        val denied = tools.any { (it as? OpenCodeTranscriptItem.Tool)?.call?.decline == OpenCodeToolCall.Decline.Denied }
        // A denied call is an answer: a quiet cue, like a failed notice's.
        val label = activity(tools) ?: localizedPlural(R.plurals.transcript_tool_group_used, toolCount, toolCount)
        return label to (failedNotices(tools) ?: if (denied) localized(R.string.transcript_tool_denied) else null)
    }

    /**
     * What the group did, as the desktop's activity label says it: “Edited config.ts · Ran 1 command
     * · Read 2 files, 1 search”. A Code Mode script counts as the calls it made. Null when nothing
     * in the group is counted.
     */
    fun activity(tools: List<OpenCodeTranscriptItem>): String? {
        val files = LinkedHashSet<String>()
        val reads = HashSet<String>()
        val namespaces = LinkedHashSet<String>()
        val used = LinkedHashSet<String>()
        var commands = 0
        var searches = 0
        var webSearches = 0
        var pages = 0
        var skills = 0
        var modelCalls = 0
        var subagents = 0
        var bareScripts = 0

        fun record(name: String, path: String?, changed: List<String>) {
            when (name) {
                "edit", "write", "patch" -> if (changed.isEmpty()) path?.let { files += it } else files += changed
                "shell" -> commands += 1
                // A read with no path yet is still its own file.
                "read" -> reads += path ?: "#${reads.size}"
                "glob", "grep", "list", "search", "codemode_search" -> searches += 1
                "websearch" -> webSearches += 1
                "webfetch" -> pages += 1
                "skill" -> skills += 1
                "llm" -> modelCalls += 1
                "subagent" -> subagents += 1
                else -> if ('.' in name) namespaces += name.substringBefore('.') else used += OpenCodeToolCall.displayName(name)
            }
        }

        for (item in tools) {
            val call = (item as? OpenCodeTranscriptItem.Tool)?.call ?: continue
            if (call.name != "execute") {
                val (name, _) = InlineToolRow.normalized(call.name, emptyMap())
                // A call a script made several times in a row is one row, and still that many calls.
                val repeats = (call.metadata[InlineToolRow.REPEAT_COUNT] as? OpenCodeJSONValue.Number)?.value?.toInt() ?: 1
                repeat(repeats) { record(name, call.inputPath, call.fileChanges.map { it.path }) }
                continue
            }
            val rows = (call.metadata["toolCalls"] as? OpenCodeJSONValue.Array)?.values.orEmpty()
            var counted = false
            for (value in rows) {
                val row = value.obj ?: continue
                val tool = row["tool"]?.string?.nonEmpty ?: continue
                val (name, input) = InlineToolRow.normalized(tool, row["input"]?.obj.orEmpty())
                // The script's file changes say what it edited.
                val path = listOf("path", "filePath", "file_path").firstNotNullOfOrNull { input[it]?.string?.nonEmpty }
                record(name, path, emptyList())
                counted = true
            }
            for (file in call.fileChanges) files += file.path
            if (!counted && call.fileChanges.isEmpty()) bareScripts += 1
        }

        val parts = mutableListOf<String>()
        fun part(verb: Int, clauses: List<String>) {
            if (clauses.isNotEmpty()) parts += localized(R.string.transcript_activity_part, localized(verb), clauses.joinToString(", "))
        }
        fun count(plural: Int, n: Int): String? = if (n > 0) localizedPlural(plural, n, n) else null

        val edited = if (files.size > 2) listOf(localizedPlural(R.plurals.transcript_activity_files, files.size, files.size)) else files.map { it.substringAfterLast('/') }
        val explored = listOfNotNull(
            count(R.plurals.transcript_activity_files, reads.size),
            count(R.plurals.transcript_activity_searches, searches),
            count(R.plurals.transcript_activity_web_searches, webSearches),
            count(R.plurals.transcript_activity_pages, pages),
            count(R.plurals.transcript_activity_skills, skills),
        )
        // The connected tools' names go between chip edges, side by side: the header draws them as chips.
        val chips = namespaces.joinToString(" ") { "$CHIP_EDGE$it$CHIP_EDGE" }
        val usedClauses = listOfNotNull(chips.nonEmpty) +
            listOfNotNull(count(R.plurals.transcript_activity_model_calls, modelCalls), count(R.plurals.transcript_activity_subagents, subagents)) +
            used
        // A script that recorded no calls is still something that ran, when nothing else says so.
        if (edited.isEmpty() && explored.isEmpty() && usedClauses.isEmpty() && commands == 0) commands = bareScripts

        part(R.string.transcript_activity_edited, edited)
        part(R.string.transcript_activity_ran, listOfNotNull(count(R.plurals.transcript_activity_commands, commands)))
        part(R.string.transcript_activity_used, usedClauses)
        part(if (reads.isEmpty()) R.string.transcript_activity_explored else R.string.transcript_tool_read, explored)
        return parts.joinToString(" · ").nonEmpty
    }

    /**
     * The collapsed row's quiet cue: what failed among the group's background shell and subagent
     * notices (“Shell failed”), which the TUI and desktop keep in view.
     */
    fun failedNotices(tools: List<OpenCodeTranscriptItem>): String? {
        val headings = mutableListOf<String>()
        for (item in tools) {
            if (item !is OpenCodeTranscriptItem.Notice || !item.isError) continue
            val heading = TranscriptNoticeKind.headingOfNotice(item.text)
            if (heading !in headings) headings += heading
        }
        return if (headings.isEmpty()) null else headings.joinToString(", ")
    }
}

/**
 * An answered question in the band: the draft or question as a muted quote, then every option in
 * the order offered (yours primary with a ✓, the rest tertiary) and anything typed. A quoted draft
 * at the end of a question becomes the quote, and a stray “?” after its closing quote is dropped.
 */
object InlineQuestion {
    @Immutable
    data class Line(val text: String, val kind: Kind) {
        enum class Kind {
            /** A form's question title, when there are several. */
            Header,
            /** The draft or question, muted. */
            Prompt,
            /** What you chose or typed: primary, with a ✓. */
            Chosen,
            /** An option you didn't pick: tertiary. */
            Unchosen,
            /** What you decided without choosing (Dismissed): primary. */
            Decision,
            /** What the agent reports, or your reason: secondary. */
            Note,
        }
    }

    private val QUOTED_DRAFT = Regex("""(?s)(.*?)[:\s]*["“]([^"”]{20,})["”]\s*\??""")

    fun quote(text: String): String {
        val trimmed = text.trim()
        // Long enough to be a draft, so “Keep "A" or "B"?” stays a question.
        QUOTED_DRAFT.matchEntire(trimmed)?.let { return it.groupValues[2].trim() }
        return trimmed
    }

    /** Each question's option labels, aligned with `OpenCodeToolCall.questions`. */
    fun options(call: OpenCodeToolCall): List<List<String>> {
        val values = (call.input.obj?.get("questions") as? OpenCodeJSONValue.Array)?.values ?: return emptyList()
        return values.mapNotNull { value ->
            val obj = value.obj ?: return@mapNotNull null
            obj["question"]?.string?.trim()?.nonEmpty ?: return@mapNotNull null
            val options = (obj["options"] as? OpenCodeJSONValue.Array)?.values ?: return@mapNotNull emptyList()
            options.mapNotNull { (it.obj?.get("label")?.string ?: it.string)?.nonEmpty }
        }
    }

    fun lines(
        questions: List<OpenCodeQuestion>,
        options: List<List<String>>,
        answers: List<List<String>>,
        dismissed: Boolean,
        reason: String?,
    ): List<Line> {
        val lines = mutableListOf<Line>()
        for ((index, question) in questions.withIndex()) {
            if (questions.size > 1 && question.header.isNotEmpty()) lines += Line(question.header, Line.Kind.Header)
            lines += Line(quote(question.question), Line.Kind.Prompt)
            val offered = options.getOrNull(index) ?: emptyList()
            val picked = if (dismissed || index >= answers.size) emptyList() else answers[index]
            for (option in offered) lines += Line(option, if (option in picked) Line.Kind.Chosen else Line.Kind.Unchosen)
            for (typed in picked) {
                if (typed in offered) continue
                lines += Line(if (offered.isEmpty()) typed else localized(R.string.transcript_quoted, typed), Line.Kind.Chosen)
            }
            if (!dismissed && picked.isEmpty()) lines += Line(localized(R.string.transcript_question_no_answer), Line.Kind.Note)
        }
        if (dismissed) {
            lines += Line(localized(R.string.transcript_question_dismissed), Line.Kind.Decision)
            if (reason != null) lines += Line(localized(R.string.transcript_quoted, reason), Line.Kind.Note)
        }
        return lines
    }
}

/** The settled question row's words: the header, then the answer. */
@Immutable
data class QuestionRowSummary(
    val questions: List<OpenCodeQuestion>,
    val answers: List<List<String>>,
    val decline: OpenCodeToolCall.Decline?,
    val reason: String?,
) {
    constructor(questions: List<OpenCodeQuestion>, call: OpenCodeToolCall) :
        this(questions, call.questionAnswers, call.decline, call.declineReason)

    /** The leading, quieter part and the answer that follows it. */
    val parts: Pair<String, String?>
        get() {
            val header = questions.firstOrNull()?.header?.nonEmpty ?: localized(R.string.transcript_question)
            if (questions.size > 1) {
                val count = questions.size
                if (decline == null) return localizedPlural(R.plurals.transcript_question_answered_count, count, count) to null
                return localizedPlural(R.plurals.transcript_question_count, count, count) to localized(R.string.transcript_question_dismissed)
            }
            if (decline != null) return header to localized(R.string.transcript_question_dismissed)
            return header to answer(0)
        }

    val spoken: String
        get() {
            val (lead, value) = parts
            return value?.let { localized(R.string.transcript_spoken_pair, lead, it) } ?: lead
        }

    fun answer(index: Int): String {
        if (decline != null) return reason ?: localized(R.string.transcript_question_dismissed)
        val values = answers.getOrNull(index) ?: emptyList()
        return if (values.isEmpty()) localized(R.string.transcript_question_no_answer) else values.joinToString(", ")
    }
}
