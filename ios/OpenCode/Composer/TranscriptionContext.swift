import Foundation

// Compiled into OpenCode only. Mirrors Android's TranscriptionContext.kt.

nonisolated let transcriptionContextBudget = 3600
nonisolated let transcriptionContextLineBreakWeight = 3
nonisolated let transcriptionUserPrefixWeight = 8
nonisolated let transcriptionAssistantPrefixWeight = 13

nonisolated struct TranscriptionTurn: Equatable, Sendable {
  var isUser: Bool
  var text: String
}

nonisolated func extractTranscriptionTurns(_ items: [OpenCodeTranscriptItem]) -> [TranscriptionTurn] {
  items.compactMap { item in
    switch item {
    case let .userText(_, text, _, _):
      let trimmed = trimmedText(text)
      return trimmed.isEmpty ? nil : TranscriptionTurn(isUser: true, text: trimmed)
    case let .assistantMarkdown(_, blocks, _):
      let trimmed = trimmedText(OpenCodeMarkdownBlock.markdown(from: blocks))
      return trimmed.isEmpty ? nil : TranscriptionTurn(isUser: false, text: trimmed)
    default:
      return nil
    }
  }
}

nonisolated func transcriptionCharWeight(_ scalar: Unicode.Scalar) -> Int {
  if scalar.value == 32 || isAsciiAlphanumeric(scalar) { return 1 }
  return 3
}

nonisolated func transcriptionTextWeight(_ text: String) -> Int {
  var weight = 0
  for scalar in text.unicodeScalars {
    weight += transcriptionCharWeight(scalar)
  }
  return weight
}

private nonisolated func isAsciiAlphanumeric(_ scalar: Unicode.Scalar) -> Bool {
  let value = scalar.value
  return (48...57).contains(value) || (65...90).contains(value) || (97...122).contains(value)
}

private nonisolated func trimmedText(_ text: String) -> String {
  text.trimmingCharacters(in: .whitespacesAndNewlines)
}

private nonisolated func trimmingLeadingWhitespace(_ text: String) -> String {
  String(text.drop(while: \.isWhitespace))
}

private nonisolated func string(from scalars: ArraySlice<Unicode.Scalar>) -> String {
  var view = String.UnicodeScalarView()
  view.append(contentsOf: scalars)
  return String(view)
}

private nonisolated struct TailChunk {
  var text: String
  var weight: Int
  var truncated: Bool
}

private nonisolated func takeTailBudget(_ text: String, budget: Int) -> TailChunk {
  let scalars = Array(text.unicodeScalars)
  var start = scalars.count
  var used = 0
  while start > 0 {
    let weight = transcriptionCharWeight(scalars[start - 1])
    if used + weight > budget { break }
    used += weight
    start -= 1
  }
  if start == 0 { return TailChunk(text: text, weight: used, truncated: false) }
  if start == scalars.count { return TailChunk(text: "", weight: 0, truncated: true) }

  let originalStart = start
  var sliceStart = start
  if isAsciiAlphanumeric(scalars[start - 1]), isAsciiAlphanumeric(scalars[start]) {
    while sliceStart < scalars.count, isAsciiAlphanumeric(scalars[sliceStart]) {
      sliceStart += 1
    }
  }
  let candidate = trimmingLeadingWhitespace(string(from: scalars[sliceStart...]))
  let sliced = candidate.isEmpty
    ? trimmingLeadingWhitespace(string(from: scalars[originalStart...]))
    : candidate
  return TailChunk(text: sliced, weight: transcriptionTextWeight(sliced), truncated: true)
}

nonisolated func buildTranscriptionPrompt(
  directory: String?,
  turns: [TranscriptionTurn],
  draft: String,
  customPrompt: String?,
  budget: Int = transcriptionContextBudget
) -> String? {
  let trimmedDraft = trimmedText(draft)
  let trimmedCustom = trimmedText(customPrompt ?? "")
  var reserved = 0
  if !trimmedDraft.isEmpty {
    reserved += transcriptionTextWeight(trimmedDraft) + transcriptionContextLineBreakWeight
  }
  if !trimmedCustom.isEmpty {
    reserved += transcriptionTextWeight(trimmedCustom) + transcriptionContextLineBreakWeight
  }

  var remaining = max(0, budget - reserved)
  var lines: [String] = []
  if let directory, !directory.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
    let dirLine = "directory: \(directory)"
    remaining = max(0, remaining - (transcriptionTextWeight(dirLine) + transcriptionContextLineBreakWeight))
    lines.append(dirLine)
  }

  var chunks: [TranscriptionTurn] = []
  var previousIsUser: Bool? = nil
  for turn in turns.reversed() {
    if remaining <= 0 { break }
    let trimmed = trimmedText(turn.text)
    if trimmed.isEmpty { continue }
    let overhead: Int
    if previousIsUser == nil {
      overhead = turn.isUser ? transcriptionUserPrefixWeight : transcriptionAssistantPrefixWeight
    } else if previousIsUser == false, !turn.isUser {
      overhead = transcriptionContextLineBreakWeight
    } else if turn.isUser {
      overhead = transcriptionUserPrefixWeight + transcriptionContextLineBreakWeight
    } else {
      overhead = transcriptionAssistantPrefixWeight + transcriptionContextLineBreakWeight
    }
    if remaining <= overhead { break }
    let tail = takeTailBudget(trimmed, budget: remaining - overhead)
    if !tail.text.isEmpty {
      chunks.append(TranscriptionTurn(isUser: turn.isUser, text: tail.text))
      remaining -= overhead + tail.weight
      previousIsUser = turn.isUser
    }
    if tail.truncated || remaining == 0 { break }
  }

  var rendered: [String] = []
  var lastIsUser: Bool? = nil
  for chunk in chunks.reversed() {
    if !chunk.isUser, lastIsUser == false, !rendered.isEmpty {
      rendered[rendered.count - 1] += "\n" + chunk.text
    } else {
      rendered.append((chunk.isUser ? "User: " : "Assistant: ") + chunk.text)
    }
    lastIsUser = chunk.isUser
  }
  lines.append(contentsOf: rendered)

  let context = lines.isEmpty ? nil : lines.joined(separator: "\n")
  let parts = [context, draft, customPrompt]
    .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
    .filter { !$0.isEmpty }
  return parts.isEmpty ? nil : parts.joined(separator: "\n")
}
