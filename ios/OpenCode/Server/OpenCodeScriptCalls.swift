import Foundation

/// What a Code Mode script did, from its `execute` call's
/// `metadata.toolCalls`: each call it made, in order, as one line the timeline
/// can show. Back-to-back repeats are one entry with a count, and a script
/// that made more than `flattenLimit` distinct calls keeps a tally per tool
/// instead, as the desktop app's Script row does.
nonisolated struct OpenCodeScriptCalls: Equatable, Sendable {
  struct Call: Equatable, Sendable {
    enum Status: String, Equatable, Sendable {
      case running, completed, error, interrupted

      /// A repeated call reads as its most telling run.
      fileprivate var rank: Int {
        switch self {
        case .running: 3
        case .error: 2
        case .interrupted: 1
        case .completed: 0
        }
      }
    }

    /// The tool as the timeline names it: `shell`, `read`, `search`,
    /// `subagent`, `llm`, or an MCP tool's `namespace.method`.
    var tool: String
    var status: Status
    /// What it did, on one line: the command, file, pattern, query or address.
    var detail: String?
    /// The catalog namespace a `search` loaded.
    var namespace: String?
    /// How many times it ran back to back (or in all, in a tally).
    var count = 1
    /// How many of those failed.
    var failed = 0
  }

  static let metadataKey = "toolCalls"
  /// Desktop's `FLATTEN_THRESHOLD`: more distinct calls than this are tallied.
  static let flattenLimit = 10
  static let detailLimit = 160
  static let namespaceLimit = 60
  /// A tally names this many tools; any others share one “other” entry, so
  /// its counts stay exact however many tools a script reached.
  static let tallyLimit = 32
  static let otherTools = "other"
  /// More than any script runs; keeps a count read from JSON an honest `Int`.
  fileprivate static let countLimit = 1_000_000_000.0

  var calls: [Call]
  /// `calls` holds one entry per tool rather than the calls in order.
  var isTally: Bool

  var total: Int { calls.reduce(0) { $0 + $1.count } }
  var failed: Int { calls.reduce(0) { $0 + $1.failed } }

  /// Reads the server's list (`{ tool, status, input }`) or the compact one
  /// the transcript keeps (`compact`). Nil when the script called nothing.
  init?(_ value: OpenCodeJSONValue?) {
    guard case let .array(values)? = value else { return nil }
    var calls: [Call] = []
    var tallied = false
    for value in values {
      guard let object = value.object else { continue }
      let tally = object["tally"] == .bool(true)
      // A tally keeps no details, so past the limit no input is read for one.
      let detailed = !tallied && !tally && calls.count <= Self.flattenLimit
      guard let call = Call(object, detailed: detailed) else { continue }
      if tally { tallied = true }
      if !tallied, let last = calls.indices.last, calls[last].repeats(call) {
        calls[last].absorb(call)
      } else {
        calls.append(call)
      }
    }
    guard !calls.isEmpty else { return nil }
    if tallied || calls.count > Self.flattenLimit {
      self.calls = Self.tally(calls)
      isTally = true
    } else {
      self.calls = calls
      isTally = false
    }
  }

  /// The list as the transcript keeps it: a few short strings per call,
  /// whatever the script's inputs weighed. `init` reads it back unchanged.
  var compact: OpenCodeJSONValue {
    .array(calls.map { call in
      var object: [String: OpenCodeJSONValue] = [
        "tool": .string(call.tool),
        "status": .string(call.status.rawValue),
        "count": .number(Double(call.count)),
      ]
      if let detail = call.detail { object["detail"] = .string(detail) }
      if let namespace = call.namespace { object["namespace"] = .string(namespace) }
      // An error with no failure counted says so: read back without the
      // count, every one of its runs would count as failed.
      if call.failed > 0 || call.status == .error { object["failed"] = .number(Double(call.failed)) }
      if isTally { object["tally"] = .bool(true) }
      return .object(object)
    })
  }

  /// Whether any call in the list failed, as `init`'s `failed > 0` would say,
  /// without building the list or reading an input.
  static func reportsFailure(_ value: OpenCodeJSONValue?) -> Bool {
    guard case let .array(values)? = value else { return false }
    for value in values {
      guard case let .object(object) = value, case let .string(tool)? = object["tool"], !tool.isEmpty else { continue }
      if case let .number(failed)? = object["failed"], failed >= 0, failed <= countLimit {
        if failed >= 1 { return true }
      } else if object["status"] == .string(Call.Status.error.rawValue) {
        return true
      }
    }
    return false
  }

  /// One entry per tool, in the order each was first called.
  private static func tally(_ calls: [Call]) -> [Call] {
    var tools: [Call] = []
    var indices: [String: Int] = [:]
    for call in calls {
      let known = indices[call.tool]
      let tool = known == nil && tools.count >= tallyLimit - 1 ? otherTools : call.tool
      if let index = known ?? indices[tool] {
        tools[index].absorb(call)
      } else {
        indices[tool] = tools.count
        var entry = call
        entry.tool = tool
        entry.detail = nil
        entry.namespace = nil
        tools.append(entry)
      }
    }
    return tools
  }
}

nonisolated extension OpenCodeToolCall {
  /// The calls a Code Mode script made, when its `execute` call reports them.
  /// Older servers and scripts that called nothing report none.
  var scriptCalls: OpenCodeScriptCalls? {
    guard name == "execute" else { return nil }
    return OpenCodeScriptCalls(metadata[OpenCodeScriptCalls.metadataKey])
  }
}

nonisolated private extension OpenCodeScriptCalls.Call {
  /// `detailed` false leaves the detail and namespace unread: a tally drops them.
  init?(_ object: [String: OpenCodeJSONValue], detailed: Bool) {
    guard let raw = object["tool"]?.string?.nonEmpty else { return nil }
    let input = object["input"]?.object
    tool = OpenCodeScriptCalls.toolName(raw, method: input?["method"]?.string)
    status = object["status"]?.string.flatMap(Status.init(rawValue:)) ?? .completed
    if !detailed {
      (detail, namespace) = (nil, nil)
    } else if let input {
      (detail, namespace) = OpenCodeScriptCalls.summary(of: tool, input: input)
    } else {
      // The compact list, or anything shaped like it: still one bounded line.
      detail = object["detail"]?.string.map { OpenCodeScriptCalls.line($0) }?.nonEmpty
      namespace = object["namespace"]?.string.map { OpenCodeScriptCalls.line($0, limit: OpenCodeScriptCalls.namespaceLimit) }?.nonEmpty
    }
    func whole(_ key: String, atLeast floor: Double) -> Int? {
      guard case let .number(value)? = object[key], value >= floor, value <= OpenCodeScriptCalls.countLimit else { return nil }
      return Int(value)
    }
    count = whole("count", atLeast: 1) ?? 1
    failed = min(whole("failed", atLeast: 0) ?? (status == .error ? count : 0), count)
  }

  func repeats(_ next: Self) -> Bool {
    tool == next.tool && detail == next.detail && namespace == next.namespace
  }

  mutating func absorb(_ next: Self) {
    count += next.count
    failed += next.failed
    if next.status.rank > status.rank { status = next.status }
  }
}

// MARK: Naming and one-line details

nonisolated extension OpenCodeScriptCalls {
  /// The tool a script call stands for, as the desktop app normalizes it:
  /// `Bun.file` is a read, `fetch` a web fetch, `agent` a subagent.
  static func toolName(_ raw: String, method: String? = nil) -> String {
    switch raw {
    case "Bun":
      switch method {
      case "file": "read"
      case "write": "write"
      case "Glob", "glob": "glob"
      case let method?: "Bun.\(method)"
      case nil: "Bun"
      }
    case "bash": "shell"
    case "fetch": "webfetch"
    case "agent", "task": "subagent"
    case "apply_patch", "multiedit": "patch"
    default: raw
    }
  }

  /// A call's one line, and the namespace a catalog `search` loaded.
  static func summary(of tool: String, input: [String: OpenCodeJSONValue]) -> (detail: String?, namespace: String?) {
    // The first of these arguments with something to say, as one line. Inputs
    // can be whole files and prompts: `line` reads only as far as it shows.
    func text(_ keys: String..., limit: Int = detailLimit) -> String? {
      keys.lazy.compactMap { input[$0]?.string.map { line($0, limit: limit) }?.nonEmpty }.first
    }
    switch tool {
    case "shell":
      return (input["command"]?.string.flatMap(commandLine), nil)
    case "read", "write", "edit", "patch", "list":
      if let path = ["path", "filePath", "file_path"].lazy.compactMap({ input[$0]?.string?.nonEmpty }).first {
        return (fileName(path), nil)
      }
    case "glob", "grep":
      if let pattern = text("pattern", "path") { return (pattern, nil) }
    case "search":
      // Loading a namespace is the whole story; a bare query is what it looked for.
      if let namespace = text("namespace", limit: namespaceLimit) { return (nil, namespace) }
      return (text("query"), nil)
    case "subagent":
      return (text("label", "description", "prompt", limit: 100), nil)
    case "llm":
      return (text("label", "model", "prompt", limit: 100), nil)
    case "webfetch":
      if let url = input["url"]?.string?.nonEmpty { return (address(url), nil) }
    case "websearch":
      if let query = text("query") { return (query, nil) }
    case "skill":
      if let skill = text("id", "name") { return (skill, nil) }
    default:
      break
    }
    return (keyArgument(input), nil)
  }

  /// The argument that says most about an MCP or plugin tool call, tried in
  /// this order; otherwise its first short text argument.
  private static let keyArguments = [
    "command", "url", "query", "q", "pattern", "path", "filePath", "file_path", "file",
    "channel", "name", "title", "label", "text", "message", "prompt", "description",
    "ref", "selector", "channel_id", "id",
  ]
  private static let pathArguments: Set<String> = ["path", "filePath", "file_path", "file"]
  /// Arguments never shown from an unknown tool, whatever their casing or
  /// separators: `api-key`, `accessToken`, `PASSWORD`.
  private static let privateArguments = [
    "pass", "pwd", "secret", "token", "authorization", "credential", "cookie", "bearer",
    "apikey", "privatekey", "accesskey",
  ]

  static func keyArgument(_ input: [String: OpenCodeJSONValue]) -> String? {
    func text(_ key: String) -> String? {
      guard let value = input[key]?.string?.nonEmpty else { return nil }
      if pathArguments.contains(key) { return fileName(value).nonEmpty }
      if value.hasPrefix("http://") || value.hasPrefix("https://") { return address(value).nonEmpty }
      return line(value).nonEmpty
    }
    if let known = keyArguments.lazy.compactMap(text).first { return known }
    return input.keys.sorted().lazy
      .filter { key in
        let plain = key.lowercased().filter { $0.isLetter || $0.isNumber }
        return !privateArguments.contains { plain.contains($0) }
      }
      .compactMap(text).first
  }

  /// A shell command's first line that says what ran: past the shebang,
  /// comments, `set -euo pipefail`, and a leading `cd dir &&`.
  static func commandLine(_ command: String) -> String? {
    var fallback: Substring?
    var remaining = command[...]
    // Line by line, so a long script is read only as far as its first command.
    while !remaining.isEmpty {
      let end = remaining.firstIndex(where: \.isNewline) ?? remaining.endIndex
      let trimmed = remaining[..<end].drop(while: \.isWhitespace).prefix(commandScan)
      remaining = remaining[end...].dropFirst()
      if trimmed.isEmpty || trimmed.hasPrefix("#") { continue }
      if fallback == nil { fallback = trimmed }
      var rest = trimmed
      while let end = preambleEnd(rest) {
        rest = rest[end...].drop(while: \.isWhitespace)
      }
      if !rest.isEmpty { return line(String(rest)) }
    }
    return fallback.map { line(String($0)) }
  }

  /// How much of one command line is read for its preamble and detail.
  private static let commandScan = 2_000

  /// Where a leading `cd dir &&` or `set -e;` ends: the end of the line when
  /// that is all the line holds.
  private static func preambleEnd(_ text: Substring) -> Substring.Index? {
    guard text.hasPrefix("cd ") || text.hasPrefix("set ") else { return nil }
    var quote: Character?
    var index = text.startIndex
    while index < text.endIndex {
      let character = text[index]
      if let open = quote {
        if character == open { quote = nil }
      } else if character == "\"" || character == "'" {
        quote = character
      } else if character == ";" {
        return text.index(after: index)
      } else if character == "&" {
        let next = text.index(after: index)
        guard next < text.endIndex, text[next] == "&" else { return nil }
        return text.index(after: next)
      } else if character == "|" {
        return nil
      }
      index = text.index(after: index)
    }
    return text.endIndex
  }

  /// The first line with something on it, on single spaces, cut to `limit`.
  /// Reads no further than it shows, whatever the text weighs.
  static func line(_ text: String, limit: Int = detailLimit) -> String {
    var line = ""
    var length = 0
    var gap = false
    for character in text {
      if character.isNewline {
        if line.isEmpty { continue } else { break }
      }
      if character.isWhitespace {
        gap = !line.isEmpty
        continue
      }
      if gap {
        line.append(" ")
        length += 1
        gap = false
      }
      line.append(character)
      length += 1
      if length > limit { break }
    }
    guard length > limit else { return line }
    return line.prefix(limit - 1).trimmingCharacters(in: .whitespaces) + "…"
  }

  private static func fileName(_ path: String) -> String {
    line((path as NSString).lastPathComponent.nonEmpty ?? path)
  }

  /// A web address without its scheme, `www.`, query or fragment.
  static func address(_ url: String) -> String {
    guard let components = URLComponents(string: String(url.prefix(2_000)).trimmingCharacters(in: .whitespacesAndNewlines)),
          let host = components.host?.nonEmpty else { return line(url) }
    let path = components.path.hasSuffix("/") ? String(components.path.dropLast()) : components.path
    return line((host.hasPrefix("www.") ? String(host.dropFirst(4)) : host) + path)
  }
}