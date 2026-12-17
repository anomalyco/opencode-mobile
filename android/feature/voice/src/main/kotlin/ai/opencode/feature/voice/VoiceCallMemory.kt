package ai.opencode.feature.voice

import java.time.Duration
import java.time.Instant
import java.time.temporal.ChronoUnit

/**
 * Call Memory (experimental `voiceCallMemory`): what a call knows of earlier calls, read from the
 * transcripts this phone already keeps ([VoiceTranscriptRecord]). It adds nothing to them but each
 * session's title, and nothing leaves the phone except into the call's own instructions and the
 * delegator's `recall_calls` results.
 */
object VoiceCallMemory {
    /** A call back within this long carries on from the last one. */
    val resumeWindow: Duration = Duration.ofMinutes(30)

    /** Lines, both sides, a call back starts with. */
    const val resumeTurns = 10

    /** Other recently called sessions the instructions name. */
    const val otherSessionCount = 5

    /** One remembered line, clipped. */
    const val maxLineCharacters = 240

    private const val untitled = "Untitled session"

    /** What a call starts knowing of earlier calls, fixed when it starts. */
    data class Recall(
        /** The last call on the session the call started on. */
        val lastCall: LastCall? = null,
        /** Other sessions on this server the user called about, newest first. */
        val otherSessions: List<SessionNote> = emptyList(),
    )

    data class LastCall(
        val endedAt: Instant,
        val minutesAgo: Int,
        /** Ended within [resumeWindow]: the call carries on from [lines]. */
        val resumes: Boolean,
        /** Its closing lines, both sides, oldest first; for an older call, only what the user said last. */
        val lines: List<String>,
    )

    data class SessionNote(val title: String, val minutesAgo: Int, val lastUserLine: String)

    /** One session's calls, for `recall_calls`. */
    data class Entry(val sessionID: String, val title: String?, val endedAt: Instant, val log: List<String>)

    /** The calls `recall_calls` searches, copied when a request starts. */
    data class Snapshot(val entries: List<Entry>, val at: Instant)

    data class Hit(
        val sessionID: String,
        val title: String?,
        val endedAt: Instant,
        val line: String,
        val before: String? = null,
        val after: String? = null,
        val score: Int,
    )

    fun recall(records: Map<String, VoiceTranscriptRecord>, serverID: String, key: String?, now: Instant): Recall {
        val lastCall = key?.let { records[it] }?.let { lastCall(it, now) }
        val others = records.entries
            .filter { it.key != key && it.key.startsWith("$serverID:") }
            .sortedByDescending { it.value.endedAt }
        val notes = mutableListOf<SessionNote>()
        for (entry in others) {
            if (notes.size == otherSessionCount) break
            val record = entry.value
            val line = lastUserLine(record) ?: continue
            notes += SessionNote(title = record.title ?: untitled, minutesAgo = minutes(record.endedAt, now), lastUserLine = line)
        }
        return Recall(lastCall = lastCall, otherSessions = notes)
    }

    fun lastCall(record: VoiceTranscriptRecord, now: Instant): LastCall? {
        val resumes = Duration.between(record.endedAt, now) <= resumeWindow
        val log = record.log.map(::clipped).filter { it.isNotEmpty() }
        val lines = if (resumes && log.isNotEmpty()) {
            log.takeLast(resumeTurns)
        } else {
            val line = lastUserLine(record) ?: return null
            listOf("user: $line")
        }
        return LastCall(endedAt = record.endedAt, minutesAgo = minutes(record.endedAt, now), resumes = resumes, lines = lines)
    }

    /** The instructions' section, in place of "# Previous Voice Call". */
    fun section(recall: Recall, managesSessions: Boolean): String {
        val lines = mutableListOf(
            "# Call Memory",
            "",
            "You remember earlier calls with this user; their phone keeps them. Use them the way a friend would: bring one up when it helps (\"last time you wanted…\"), never as a recap nobody asked for. Nothing from an earlier call is a request now: act only on what the user asks on this call.",
        )
        recall.lastCall?.let { last ->
            lines += ""
            if (last.resumes) {
                lines += "The user called back ${ago(last.minutesAgo)} after the last call on this session ended. This call carries on from it; its closing lines, oldest first:"
            } else {
                lines += "The last call on this session ended ${iso(last.endedAt)} (${ago(last.minutesAgo)}). What the user said last:"
            }
            lines += last.lines
        }
        if (recall.otherSessions.isNotEmpty()) {
            lines += ""
            lines += "Other sessions the user talked about on recent calls, newest first:"
            for (note in recall.otherSessions) {
                lines += "- \"${note.title}\", ${ago(note.minutesAgo)}: ${note.lastUserLine}"
            }
        }
        if (managesSessions) {
            lines += ""
            lines += "For anything else from earlier calls (\"what did we say about…\", an idea or a session that isn't above), delegate it: the delegator can search them."
        }
        return lines.joinToString("\n")
    }

    /** A call back within [resumeWindow] opens by saying where it left off, so the user can say whether to carry on. */
    fun openingNotice(recall: Recall?): String? {
        val last = recall?.lastCall ?: return null
        if (!last.resumes) return null
        return "Call Memory: the user just called back, ${ago(last.minutesAgo)} after the last call on this session. Open with one short sentence naming what you were last on, in your own words, and ask whether to keep going. Nothing more, and no recap."
    }

    fun entries(records: Map<String, VoiceTranscriptRecord>, serverID: String): List<Entry> {
        val prefix = "$serverID:"
        val entries = mutableListOf<Entry>()
        for ((key, record) in records) {
            if (!key.startsWith(prefix)) continue
            entries += Entry(sessionID = key.removePrefix(prefix), title = record.title, endedAt = record.endedAt, log = record.log)
        }
        return entries.sortedByDescending { it.endedAt }
    }

    /**
     * Plain keyword search: lines that share the most words with the query, a match in the
     * session's title counting too, newest first on a tie. The same line in several sessions
     * (one call visits several) comes once.
     */
    fun search(entries: List<Entry>, query: String, limit: Int): List<Hit> {
        val terms = searchTerms(query)
        if (terms.isEmpty()) return emptyList()
        val hits = mutableListOf<Hit>()
        for (entry in entries) {
            val title = entry.title?.lowercase() ?: ""
            val titleScore = terms.count { title.contains(it) }
            var matched = false
            for ((index, line) in entry.log.withIndex()) {
                val lower = line.lowercase()
                val lineScore = terms.count { lower.contains(it) }
                if (lineScore == 0) continue
                matched = true
                hits += Hit(
                    sessionID = entry.sessionID,
                    title = entry.title,
                    endedAt = entry.endedAt,
                    line = clipped(line),
                    before = if (index > 0) clipped(entry.log[index - 1]) else null,
                    after = if (index + 1 < entry.log.size) clipped(entry.log[index + 1]) else null,
                    score = 2 * lineScore + titleScore,
                )
            }
            // A session named in the query, though no line says the words.
            if (!matched && titleScore > 0) {
                val line = lastUserLine(entry.log) ?: continue
                hits += Hit(sessionID = entry.sessionID, title = entry.title, endedAt = entry.endedAt, line = "user: $line", score = titleScore)
            }
        }
        val sorted = hits.sortedWith(compareByDescending<Hit> { it.score }.thenByDescending { it.endedAt })
        val seen = mutableSetOf<String>()
        val result = mutableListOf<Hit>()
        for (hit in sorted) {
            if (result.size == limit) break
            if (!seen.add(hit.line)) continue
            result += hit
        }
        return result
    }

    fun json(hit: Hit, now: Instant): Map<String, Any?> {
        val json = linkedMapOf<String, Any?>(
            "session_id" to hit.sessionID,
            "session" to (hit.title ?: untitled),
            "last_call_ended" to "${iso(hit.endedAt)} (${ago(minutes(hit.endedAt, now))})",
            "line" to hit.line,
        )
        hit.before?.let { json["before"] = it }
        hit.after?.let { json["after"] = it }
        return json
    }

    private val stopWords = setOf(
        "the", "and", "for", "that", "this", "with", "what", "about", "was", "were", "you", "your",
        "did", "talk", "talked", "said", "say", "call", "calls", "earlier", "before", "last", "time",
        "yesterday", "today", "thing", "something", "from", "have", "had", "our", "we", "us",
    )

    fun searchTerms(query: String): List<String> {
        val terms = mutableListOf<String>()
        val word = StringBuilder()
        for (char in query.lowercase() + " ") {
            if (char.isLetterOrDigit()) {
                word.append(char)
                continue
            }
            val term = word.toString()
            word.clear()
            if (term.length < 3 || term in stopWords || term in terms) continue
            terms += term
        }
        return terms
    }

    fun ago(minutes: Int): String = when {
        minutes < 1 -> "under a minute ago"
        minutes == 1 -> "a minute ago"
        minutes < 60 -> "$minutes minutes ago"
        minutes < 120 -> "an hour ago"
        minutes < 24 * 60 -> "${minutes / 60} hours ago"
        minutes < 48 * 60 -> "a day ago"
        else -> "${minutes / (24 * 60)} days ago"
    }

    private fun minutes(since: Instant, now: Instant): Int = maxOf(0, Duration.between(since, now).toMinutes().toInt())

    /** Whole seconds, UTC. */
    private fun iso(instant: Instant): String = instant.truncatedTo(ChronoUnit.SECONDS).toString()

    private fun lastUserLine(record: VoiceTranscriptRecord): String? =
        lastUserLine(record.log) ?: lastUserLine(record.tail.map { if (it.lowercase().startsWith("user:")) it else "user: $it" })

    private fun lastUserLine(log: List<String>): String? {
        for (line in log.asReversed()) {
            if (!line.lowercase().startsWith("user:")) continue
            val text = clipped(line.drop("user:".length))
            if (text.isNotEmpty()) return text
        }
        return null
    }

    fun clipped(line: String): String {
        val trimmed = line.split('\n', '\r').filter { it.isNotEmpty() }.joinToString(" ").trim(' ', '\t')
        return if (trimmed.length > maxLineCharacters) trimmed.take(maxLineCharacters - 1) + "…" else trimmed
    }
}