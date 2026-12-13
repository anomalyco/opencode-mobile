import Foundation

/// One row for what a Code Mode script did: a call it made, shown as the call
/// itself (“Shell  cargo test  ×3”), or the script as a whole when it made
/// too many to list (“Script  24 calls · Shell ×18, Read ×6”). Pure, so the
/// naming and merging are unit-tested apart from the views.
nonisolated struct InlineScriptLine: Equatable, Sendable {
  enum Kind: Equatable, Sendable {
    /// A call: a neighbour that reads the same joins it as a count.
    case call
    /// A read: settled neighbours join it, “Read a.md, b.md”.
    case read
    /// The script itself: its tally, or how it failed. Never merges.
    case script
  }

  var name: String
  var detail: String?
  var kind = Kind.call
  /// Only commands are mono.
  var detailIsCommand = false
  /// How many times it ran: “×3” past one.
  var count = 1
  var isFailed = false
  var isRunning = false
  /// The files a joined read row names, so one is never listed twice.
  private var files: [String] = []

  init(
    name: String,
    detail: String? = nil,
    kind: Kind = .call,
    detailIsCommand: Bool = false,
    count: Int = 1,
    isFailed: Bool = false,
    isRunning: Bool = false
  ) {
    self.name = name
    self.detail = detail
    self.kind = kind
    self.detailIsCommand = detailIsCommand
    self.count = count
    self.isFailed = isFailed
    self.isRunning = isRunning
  }

  /// The rows an `execute` call opens into, or nil when it reports no calls
  /// (an older server, or a script that called nothing).
  static func lines(for call: OpenCodeToolCall) -> [InlineScriptLine]? {
    guard call.decline == nil, let script = call.scriptCalls else { return nil }
    let live = call.status == .running || call.status == .streaming
    if script.isTally { return [tally(script, failed: call.scriptFailed, live: live)] }
    var lines = script.calls.map { line($0, live: live) }
    // The desktop app's script error card: a script that failed on its own,
    // not through its last call, says so after the calls it made.
    if call.scriptFailed, script.calls.last(where: { $0.status != .interrupted })?.status != .error {
      lines.append(.init(name: "Script", detail: failure(of: call), kind: .script, isFailed: true))
    }
    return lines
  }

  /// This row with a settled neighbour folded in, or nil when the two read
  /// differently and each keeps its own row.
  func merging(_ next: Self) -> Self? {
    guard kind != .script, kind == next.kind, name == next.name, detailIsCommand == next.detailIsCommand,
          !isFailed, !isRunning, !next.isFailed, !next.isRunning else { return nil }
    var merged = self
    if files.isEmpty, detail == next.detail {
      merged.count += next.count
      return merged
    }
    guard kind == .read, count == 1, next.count == 1, let detail, let file = next.detail else { return nil }
    let listed = files.isEmpty ? [detail] : files
    guard !listed.contains(file) else { return merged }
    merged.files = listed + [file]
    merged.detail = merged.files.joined(separator: ", ")
    return merged
  }

  // MARK: Naming

  private static func line(_ call: OpenCodeScriptCalls.Call, live: Bool) -> Self {
    .init(
      name: name(of: call),
      detail: call.detail,
      kind: call.tool == "read" ? .read : .call,
      detailIsCommand: call.tool == "shell",
      count: call.count,
      // A retried call that failed once stays red, running again or not.
      isFailed: call.failed > 0,
      // A settled script's call is never still running, whatever it last reported.
      isRunning: live && call.status == .running
    )
  }

  /// A call's name as its own row would read: “Shell”, “Read”, “Loaded
  /// browse tools”, “Subagent”, “Model”, or an MCP tool in plain words.
  static func name(of call: OpenCodeScriptCalls.Call) -> String {
    if call.tool == "search", let namespace = call.namespace { return "Loaded \(namespace) tools" }
    return name(ofTool: call.tool, tallied: false)
  }

  private static func name(ofTool tool: String, tallied: Bool) -> String {
    switch tool {
    case "search": tallied ? "Tool search" : "Searched tools"
    case "llm": "Model"
    default: readableName(tool)
    }
  }

  /// `browse.click` is “Browse click”, and a method that repeats its server's
  /// name says it once: `anomaly_slack.slack_send_message` is “Anomaly slack
  /// send message”.
  static func readableName(_ tool: String) -> String {
    guard tool.contains(".") else { return OpenCodeToolCall.displayName(for: tool) }
    var words: [Substring] = []
    for segment in tool.split(separator: ".") {
      var next = segment.split(whereSeparator: { $0 == "_" || $0 == "-" })[...]
      if let last = words.last, let first = next.first, last.lowercased() == first.lowercased() { next = next.dropFirst() }
      words += next
    }
    let joined = words.joined(separator: " ")
    return joined.prefix(1).uppercased() + joined.dropFirst()
  }

  /// “24 calls · Shell ×18, Read ×6”: the most-called tools first, or just
  /// “Shell ×25” when the script only called one.
  private static func tally(_ script: OpenCodeScriptCalls, failed: Bool, live: Bool) -> Self {
    var counts: [(name: String, count: Int)] = []
    for call in script.calls {
      let label = name(ofTool: call.tool, tallied: true)
      if let index = counts.firstIndex(where: { $0.name == label }) {
        counts[index].count += call.count
      } else {
        counts.append((label, call.count))
      }
    }
    // Stable, so tools called equally often keep the order they first ran in.
    let ranked = counts.enumerated()
      .sorted { $0.element.count != $1.element.count ? $0.element.count > $1.element.count : $0.offset < $1.offset }
      .map(\.element)
    var shown = ranked.prefix(tallyLimit).map { $0.count > 1 ? "\($0.name) ×\($0.count)" : $0.name }
    if ranked.count > tallyLimit { shown.append("+\(ranked.count - tallyLimit) more") }
    var parts = [shown.joined(separator: ", ")]
    if ranked.count > 1 { parts.insert("\(script.total) calls", at: 0) }
    if script.failed > 0 { parts.append("\(script.failed) failed") }
    return .init(
      name: "Script",
      detail: parts.joined(separator: " · "),
      kind: .script,
      isFailed: failed || script.failed > 0,
      isRunning: live
    )
  }

  private static let tallyLimit = 3

  /// Why the script failed, on one line: its error, else what it printed.
  private static func failure(of call: OpenCodeToolCall) -> String? {
    let raw = (call.status == .error ? call.error : nil) ?? call.output.joined(separator: "\n")
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    let message = trimmed.hasPrefix("Error:") ? String(trimmed.dropFirst(6)) : trimmed
    return OpenCodeScriptCalls.line(message).nonEmpty
  }
}

nonisolated extension OpenCodeToolCall {
  /// A Code Mode script that threw: its `execute` call errored, or completed
  /// with `metadata.error`, which is how the server reports an uncaught error.
  var scriptFailed: Bool {
    name == "execute" && decline == nil && (status == .error || metadata["error"] == .bool(true))
  }

  /// The call failed, or it is a script that threw or had a call fail: what
  /// the Used N header counts as failed.
  var countsAsFailed: Bool {
    guard decline == nil else { return false }
    if status == .error || scriptFailed { return true }
    // The header asks every time a collapsed group is drawn: scan, don't decode.
    return name == "execute" && OpenCodeScriptCalls.reportsFailure(metadata[OpenCodeScriptCalls.metadataKey])
  }
}