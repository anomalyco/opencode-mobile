import Foundation

/// What one push notification shows and offers, before any UserNotifications type is involved.
nonisolated struct PushShown: Equatable, Sendable {
  enum Kind: Equatable, Sendable {
    case permission, question, finished, failed, other
  }

  enum Action: Equatable, Sendable {
    case allow, alwaysAllow, deny, answerTyped, replyToSession, open
  }

  struct Row: Equatable, Sendable {
    var label: String
    var description: String?
    var value: String
  }

  var kind: Kind
  var title: String
  /// One-line summary for collapsed display (and the subtitle/body when there is no expanded detail).
  var text: String
  /// Expanded text when it differs from `text`.
  var expandedText: String
  /// Commands, paths or URLs, each on its own line.
  var code: [String] = []
  var note: String? = nil
  /// A question's options shown in the notification body.
  var rows: [Row] = []
  /// How many options didn't fit in `rows`.
  var more: Int = 0
  var actions: [Action] = []

  init(
    kind: Kind,
    title: String,
    text: String,
    expandedText: String? = nil,
    code: [String] = [],
    note: String? = nil,
    rows: [Row] = [],
    more: Int = 0,
    actions: [Action] = []
  ) {
    self.kind = kind
    self.title = title
    self.text = text
    self.expandedText = expandedText ?? text
    self.code = code
    self.note = note
    self.rows = rows
    self.more = more
    self.actions = actions
  }

  /// Subtitle and body rendered into `UNMutableNotificationContent`.
  var notificationSubtitle: String {
    kind == .permission && !code.isEmpty ? expandedText : ""
  }

  var notificationBody: String {
    var parts: [String] = []
    if kind == .permission && !code.isEmpty {
      parts.append(code.joined(separator: "\n"))
    } else {
      parts.append(expandedText)
    }
    if !rows.isEmpty {
      var optionLines: [String] = []
      for row in rows {
        optionLines.append("• \(row.label)")
      }
      if more > 0 {
        optionLines.append(more == 1 ? "1 more option" : "\(more) more options")
      }
      parts.append(optionLines.joined(separator: "\n"))
    }
    if let note {
      parts.append(note)
    }
    return parts.joined(separator: "\n")
  }

  private static let maximumRows = 3
  private static let maximumQuestionWithRows = 120
  private static let maximumCodeLines = 8
  static let defaultCodeColumns = 36
  private static let maximumAnswerLines = 7
  private static let charactersPerLine = 38

  /// Nil for a message that shows nothing: a clear, or one without text.
  static func from(_ message: PushMessage, codeColumns: Int = defaultCodeColumns) -> PushShown? {
    if message.type == "clear" { return nil }
    let title = nonBlank(message.title) ?? NotificationContent.placeholderTitle
    if message.version == 1 {
      if let permission = message.permission { return makePermission(title: title, permission, columns: codeColumns) }
      if let form = message.form { return makeQuestion(title: title, form, body: message.body) }
      if let turn = message.turn, let shown = makeTurn(title: title, turn) { return shown }
    }
    guard let body = nonBlank(message.body) else { return nil }
    return PushShown(kind: .other, title: title, text: body)
  }

  private static func makePermission(title: String, _ permission: PushMessage.Permission, columns: Int) -> PushShown {
    let anything = permission.resources == ["*"]
    let count = anything ? 1 : (permission.resourceCount ?? max(permission.resources.count, 1))
    let summary: String
    switch permission.action {
    case nil:
      summary = "Needs permission"
    case "shell":
      summary = count == 1 ? "Wants to run a command" : "Wants to run \(count) commands"
    case "edit":
      summary = count == 1 ? "Wants to edit a file" : "Wants to edit \(count) files"
    case "read":
      summary = count == 1 ? "Wants to read a file" : "Wants to read \(count) files"
    case "webfetch":
      summary = "Wants to fetch a page"
    case "websearch":
      summary = "Wants to search the web"
    case "external_directory":
      summary = "Wants to use a folder outside the project"
    case let action?:
      summary = "Wants to use \(action)"
    }
    let resources = anything ? [] : permission.resources
    let text = resources.first.map { "\(summary): \($0)" } ?? summary
    let prompt = permission.action == "shell" ? "$ " : ""
    let code = resources.map { prompt + $0 }
    var lines = 0
    var visible = 0
    for item in code {
      if lines < maximumCodeLines { visible += 1 }
      lines += wrapped(item, columns: columns).count
    }
    let complete = permission.resourceCount.map { code.count >= $0 } ?? true
    var actions: [Action] = []
    // A request that isn't shown in full can't be judged from the notification.
    if permission.truncated || !complete || lines > maximumCodeLines {
      actions.append(.open)
    } else {
      if permission.decisions.contains("once") { actions.append(.allow) }
      if permission.decisions.contains("always") { actions.append(.alwaysAllow) }
      if permission.decisions.contains("reject") { actions.append(.deny) }
    }
    let hidden = count - visible
    let note = (hidden > 0 && !code.isEmpty) ? "\(hidden) more" : nil
    return PushShown(
      kind: .permission,
      title: title,
      text: text,
      expandedText: summary,
      code: Array(code.prefix(visible)),
      note: note,
      actions: actions
    )
  }

  private static func makeQuestion(title: String, _ form: PushMessage.Form, body: String?) -> PushShown {
    let field = form.fields.first
    let question = nonBlank(field?.description) ?? nonBlank(field?.title) ?? nonBlank(body) ?? "Has a question"
    // A question that opens with a plan asks in its last line.
    let lastLine = question.split(whereSeparator: \.isNewline).reversed()
      .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
      .first { !$0.isEmpty }
    let text = lastLine ?? question
    let answerable = form.inlineReply && form.fieldCount == 1 && form.fields.count == 1 && field?.type == "string"
    let isShort = question.count <= maximumQuestionWithRows && !question.contains("\n")
    guard let field, answerable, isShort else {
      let optionCount = field?.options.count ?? 0
      let note: String?
      if form.fieldCount > 1 {
        note = "Question 1 of \(form.fieldCount)"
      } else if optionCount > 0 {
        note = optionCount == 1 ? "1 option" : "\(optionCount) options"
      } else {
        note = nil
      }
      return PushShown(kind: .question, title: title, text: text, expandedText: question, note: note, actions: [.open])
    }
    var rows: [Row] = []
    for option in field.options.prefix(maximumRows) {
      rows.append(Row(label: option.label, description: option.description, value: option.value ?? option.label))
    }
    // iOS notification categories have static titles, so option rows aren't buttons here;
    // custom string questions offer a typed Reply and option-only questions offer Open.
    let actions: [Action] = field.custom ? [.answerTyped] : [.open]
    return PushShown(
      kind: .question,
      title: title,
      text: text,
      expandedText: question,
      rows: rows,
      more: field.options.count - rows.count,
      actions: actions
    )
  }

  private static func makeTurn(title: String, _ turn: PushMessage.Turn) -> PushShown? {
    var jobs = 0
    for count in turn.background.values { jobs += count }
    let note: String? = jobs > 0 ? (jobs == 1 ? "1 background job still running" : "\(jobs) background jobs still running") : nil
    if turn.outcome == "succeeded" {
      let lines = plainLines(turn.text ?? "")
      if lines.isEmpty {
        return PushShown(kind: .finished, title: title, text: "Finished", note: note, actions: [.replyToSession])
      }
      let room = note == nil ? maximumAnswerLines : maximumAnswerLines - 2
      return PushShown(
        kind: .finished,
        title: title,
        text: lines[lines.count - 1],
        expandedText: ending(lines, room: room),
        note: note,
        actions: [.replyToSession]
      )
    }
    if turn.outcome != "failed" { return nil }
    return PushShown(kind: .failed, title: title, text: failure(turn), note: note, actions: [.replyToSession])
  }

  static func wrapped(_ text: String, columns: Int) -> [String] {
    var lines: [String] = []
    for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
      var current = ""
      for wordSub in line.split(separator: " ", omittingEmptySubsequences: false) {
        let word = String(wordSub)
        let joined = current.isEmpty ? word : "\(current) \(word)"
        if joined.count <= columns {
          current = joined
          continue
        }
        if !current.isEmpty { lines.append(current) }
        var rest = word
        while rest.count > columns {
          lines.append(String(rest.prefix(columns)))
          rest = String(rest.dropFirst(columns))
        }
        current = rest
      }
      lines.append(current)
    }
    return lines
  }

  /// Markdown as the plain lines a notification can show.
  private static func plainLines(_ markdown: String) -> [String] {
    var lines: [String] = []
    for raw in markdown.split(whereSeparator: \.isNewline) {
      var line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
      if line.hasPrefix("```") { continue }
      line = line.replacingOccurrences(of: #"^#{1,6}\s+"#, with: "", options: .regularExpression)
      line = line.replacingOccurrences(of: #"^[-*+]\s+"#, with: "• ", options: .regularExpression)
      line = line.replacingOccurrences(of: #"\[([^\]]+)]\([^)]*\)"#, with: "$1", options: .regularExpression)
      line = line.replacingOccurrences(of: "**", with: "")
      line = line.replacingOccurrences(of: "__", with: "")
      line = line.replacingOccurrences(of: "`", with: "")
      if !line.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        lines.append(line)
      }
    }
    return lines
  }

  /// The last of `lines` that fit in `room` wrapped lines: an answer's conclusion comes last.
  private static func ending(_ lines: [String], room: Int) -> String {
    var kept: [String] = []
    var left = room
    for line in lines.reversed() {
      let height = (line.count + charactersPerLine - 1) / charactersPerLine
      if height > left {
        if kept.isEmpty {
          let tail = String(line.suffix(left * charactersPerLine))
          if let space = tail.firstIndex(of: " ") {
            kept.insert("…" + tail[tail.index(after: space)...], at: 0)
          } else {
            kept.insert("…" + tail, at: 0)
          }
        }
        break
      }
      kept.insert(line, at: 0)
      left -= height
    }
    return kept.joined(separator: "\n")
  }

  private static func failure(_ turn: PushMessage.Turn) -> String {
    if turn.errorType == "provider.rate-limit" {
      let seconds = Int((turn.retryAfterMs ?? 0) / 1000)
      if seconds <= 0 { return "Rate limited" }
      if seconds < 90 {
        return seconds == 1 ? "Rate limited. Try again in 1 second." : "Rate limited. Try again in \(seconds) seconds."
      }
      let minutes = seconds / 60
      return minutes == 1 ? "Rate limited. Try again in 1 minute." : "Rate limited. Try again in \(minutes) minutes."
    }
    if turn.errorType == "provider.auth" {
      return "The provider didn’t accept the sign-in"
    }
    return nonBlank(turn.errorMessage) ?? "Failed"
  }

  private static func nonBlank(_ value: String?) -> String? {
    guard let value, !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
    return value
  }
}
