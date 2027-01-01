package ai.opencode.feature.composer

import ai.opencode.server.model.OpenCodeTranscriptItem

const val TRANSCRIPTION_CONTEXT_BUDGET = 3600
const val TRANSCRIPTION_CONTEXT_LINE_BREAK_WEIGHT = 3
const val USER_PREFIX_WEIGHT = 8
const val ASSISTANT_PREFIX_WEIGHT = 13

data class TranscriptionTurn(val isUser: Boolean, val text: String)

fun extractTranscriptionTurns(items: List<OpenCodeTranscriptItem>): List<TranscriptionTurn> =
    items.mapNotNull { item ->
        when (item) {
            is OpenCodeTranscriptItem.UserText -> item.text.trim().takeIf { it.isNotEmpty() }?.let { TranscriptionTurn(isUser = true, text = it) }
            is OpenCodeTranscriptItem.AssistantMarkdown ->
                item.text.trim().takeIf { it.isNotEmpty() }?.let { TranscriptionTurn(isUser = false, text = it) }
            else -> null
        }
    }

fun transcriptionCharWeight(codePoint: Int): Int = when {
    codePoint == ' '.code -> 1
    isAsciiAlphanumeric(codePoint) -> 1
    else -> 3
}

fun transcriptionTextWeight(text: String): Int {
    var weight = 0
    var index = 0
    while (index < text.length) {
        val codePoint = Character.codePointAt(text, index)
        weight += transcriptionCharWeight(codePoint)
        index += Character.charCount(codePoint)
    }
    return weight
}

private fun isAsciiAlphanumeric(codePoint: Int): Boolean =
    codePoint in '0'.code..'9'.code || codePoint in 'A'.code..'Z'.code || codePoint in 'a'.code..'z'.code

private data class TailChunk(val text: String, val weight: Int, val truncated: Boolean)

private fun takeTailBudget(text: String, budget: Int): TailChunk {
    var start = text.length
    var used = 0
    while (start > 0) {
        val codePoint = Character.codePointBefore(text, start)
        val weight = transcriptionCharWeight(codePoint)
        if (used + weight > budget) break
        used += weight
        start -= Character.charCount(codePoint)
    }
    if (start == 0) return TailChunk(text, used, false)
    if (start == text.length) return TailChunk("", 0, true)

    val originalStart = start
    var sliceStart = start
    if (isAsciiAlphanumeric(Character.codePointBefore(text, start)) && isAsciiAlphanumeric(Character.codePointAt(text, start))) {
        while (sliceStart < text.length) {
            val codePoint = Character.codePointAt(text, sliceStart)
            if (!isAsciiAlphanumeric(codePoint)) break
            sliceStart += Character.charCount(codePoint)
        }
    }
    val candidate = text.substring(sliceStart).trimStart()
    val sliced = candidate.ifEmpty { text.substring(originalStart).trimStart() }
    return TailChunk(sliced, transcriptionTextWeight(sliced), true)
}

fun buildTranscriptionPrompt(directory: String?, turns: List<TranscriptionTurn>, draft: String, customPrompt: String?): String? {
    val trimmedDraft = draft.trim()
    val trimmedCustom = customPrompt?.trim().orEmpty()
    var reserved = 0
    if (trimmedDraft.isNotEmpty()) reserved += transcriptionTextWeight(trimmedDraft) + TRANSCRIPTION_CONTEXT_LINE_BREAK_WEIGHT
    if (trimmedCustom.isNotEmpty()) reserved += transcriptionTextWeight(trimmedCustom) + TRANSCRIPTION_CONTEXT_LINE_BREAK_WEIGHT

    var remaining = (TRANSCRIPTION_CONTEXT_BUDGET - reserved).coerceAtLeast(0)
    val lines = mutableListOf<String>()
    if (!directory.isNullOrBlank()) {
        val dirLine = "directory: $directory"
        remaining = (remaining - (transcriptionTextWeight(dirLine) + TRANSCRIPTION_CONTEXT_LINE_BREAK_WEIGHT)).coerceAtLeast(0)
        lines.add(dirLine)
    }

    val chunks = mutableListOf<TranscriptionTurn>()
    var prev: Boolean? = null
    for (turn in turns.asReversed()) {
        if (remaining <= 0) break
        val trimmed = turn.text.trim()
        if (trimmed.isEmpty()) continue
        val overhead = when {
            prev == null && turn.isUser -> USER_PREFIX_WEIGHT
            prev == null && !turn.isUser -> ASSISTANT_PREFIX_WEIGHT
            prev == false && !turn.isUser -> TRANSCRIPTION_CONTEXT_LINE_BREAK_WEIGHT
            turn.isUser -> USER_PREFIX_WEIGHT + TRANSCRIPTION_CONTEXT_LINE_BREAK_WEIGHT
            else -> ASSISTANT_PREFIX_WEIGHT + TRANSCRIPTION_CONTEXT_LINE_BREAK_WEIGHT
        }
        if (remaining <= overhead) break
        val tail = takeTailBudget(trimmed, remaining - overhead)
        if (tail.text.isNotEmpty()) {
            chunks.add(TranscriptionTurn(turn.isUser, tail.text))
            remaining -= overhead + tail.weight
            prev = turn.isUser
        }
        if (tail.truncated || remaining == 0) break
    }

    val rendered = mutableListOf<String>()
    var lastIsUser: Boolean? = null
    for (chunk in chunks.asReversed()) {
        if (!chunk.isUser && lastIsUser == false) {
            rendered[rendered.lastIndex] = rendered.last() + "\n" + chunk.text
        } else {
            rendered.add((if (chunk.isUser) "User: " else "Assistant: ") + chunk.text)
        }
        lastIsUser = chunk.isUser
    }
    lines.addAll(rendered)

    val context = lines.takeIf { it.isNotEmpty() }?.joinToString("\n")
    return listOfNotNull(context, draft, customPrompt)
        .map { it.trim() }
        .filter { it.isNotEmpty() }
        .joinToString("\n")
        .ifEmpty { null }
}
