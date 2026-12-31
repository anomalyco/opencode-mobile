import SwiftUI

/// A permission in a line or two: its tool arguments, its command flattened
/// onto one line, the file it edits, or what it reaches.
struct PermissionSummary: Equatable {
  var text: String
  var isCode: Bool

  init(permission: OpenCodePermissionRequest, command: String?) {
    if let preview = permission.filePreview {
      let lines = preview.patch.split(separator: "\n", omittingEmptySubsequences: false)
      let added = lines.filter { $0.hasPrefix("+") && !$0.hasPrefix("+++") }.count
      let removed = lines.filter { $0.hasPrefix("-") && !$0.hasPrefix("---") }.count
      text = "\((preview.file as NSString).lastPathComponent)  +\(added) −\(removed)"
      isCode = false
    } else if let arguments = PermissionArguments(permission, command: command, limits: .summary) {
      text = arguments.joined(", ")
      isCode = true
    } else if let command {
      text = Self.flattened(command)
      isCode = true
    } else {
      text = Self.flattened(permission.resources.joined(separator: " "))
      isCode = !permission.resources.isEmpty
    }
  }

  static func flattened(_ text: String) -> String {
    text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
  }
}

/// The arguments a tool call asks to run with (`metadata.input`), as one
/// escaped and bounded `key: value` row each, in key order. They replace
/// the lone `*` resource an MCP tool asks for. The command, when there is
/// one, and any other resources come first.
struct PermissionArguments: Equatable {
  struct Row: Equatable {
    /// Nil for a command no argument states, a resource, or the count of
    /// rows left out.
    var key: String?
    var value: String

    var text: String { key.map { "\($0): \(value)" } ?? value }
  }

  /// How many rows show, and how many Unicode scalars each key, each
  /// value, and all rows joined may take.
  struct Limits {
    var rows: Int
    var key: Int
    var value: Int
    var total: Int

    static let summary = Limits(rows: 6, key: 24, value: 32, total: 320)
    static let preview = Limits(rows: 40, key: 64, value: 2_000, total: 8_000)
  }

  private(set) var rows: [Row] = []

  /// Nil without arguments, or when the only one is `command` itself.
  init?(_ permission: OpenCodePermissionRequest, command: String?, limits: Limits = .preview) {
    guard let input = permission.metadata?["input"]?.object, !input.isEmpty else { return nil }
    let scope = permission.resources == ["*"] ? [] : permission.resources
    var keys = input.keys.sorted()
    var entries: [(key: String?, value: OpenCodeJSONValue)] = []
    var count = scope.count + keys.count
    if let command {
      if input["command"]?.string == command {
        guard input.count > 1 else { return nil }
        keys.removeAll { $0 == "command" }
        entries.append((key: "command", value: .string(command)))
      } else {
        entries.append((key: nil, value: .string(command)))
        count += 1
      }
    }
    for resource in scope.prefix(limits.rows) { entries.append((key: nil, value: .string(resource))) }
    for key in keys.prefix(limits.rows) { entries.append((key: key, value: input[key] ?? .null)) }

    let shown = entries.prefix(limits.rows)
    let names = shown.map { $0.key.map { Self.field($0, limit: limits.key, isKey: true) } }
    var values = shown.map { Self.value($0.value, limit: limits.value) }
    // Room left once keys, separators, quotes, ellipses, and the closing
    // count are paid for. Both sets of limits keep this positive.
    var left = names.reduce(limits.total - 24) { $0 - ($1?.unicodeScalars.count ?? 0) - 8 }
    let lengths = values.map(\.unicodeScalars.count)
    if lengths.reduce(0, +) > left {
      // Long values split what short ones leave, so none crowds out the rest.
      var cap = limits.value
      for (index, length) in lengths.sorted().enumerated() {
        let share = left / (lengths.count - index)
        if length > share { cap = min(limits.value, max(share, 1)); break }
        left -= length
      }
      if cap < limits.value {
        values = shown.map { Self.value($0.value, limit: cap) }
      }
    }
    rows = zip(names, values).map { Row(key: $0, value: $1) }
    if count > rows.count { rows.append(Row(key: nil, value: "+\(count - rows.count) more")) }
  }

  func joined(_ separator: String) -> String { rows.map(\.text).joined(separator: separator) }

  private static func value(_ value: OpenCodeJSONValue, limit: Int) -> String {
    if let text = value.string { return field(text, limit: limit) }
    var line = Line(limit: limit)
    line.write(value)
    return line.finished
  }

  /// A string bare when it can't pass for structure, quoted otherwise.
  private static func field(_ text: String, limit: Int, isKey: Bool = false) -> String {
    let scalars = text.unicodeScalars
    let quoted = text.isEmpty
      || scalars.first?.properties.isWhitespace == true
      || scalars.last?.properties.isWhitespace == true
      || scalars.prefix(limit + 1).contains {
        ",:\"\\".unicodeScalars.contains($0) || (isKey && $0.properties.isWhitespace) || Line.escape($0) != nil
      }
    var line = Line(limit: limit)
    line.escape(text, quoted: quoted)
    return quoted ? "\"\(line.finished)\"" : line.finished
  }

  /// One line of output that stops growing at `limit` scalars.
  private struct Line {
    let limit: Int
    private var text = ""
    private var count = 0
    private var truncated = false

    init(limit: Int) { self.limit = limit }

    var finished: String { truncated ? text + "…" : text }

    /// Line breaks, control characters, and invisible formatting such as
    /// bidi overrides, spelled out.
    static func escape(_ scalar: Unicode.Scalar, quoted: Bool = false) -> String? {
      switch scalar {
      case "\n": return "\\n"
      case "\r": return "\\r"
      case "\t": return "\\t"
      case "\\" where quoted: return "\\\\"
      case "\"" where quoted: return "\\\""
      default: break
      }
      switch scalar.properties.generalCategory {
      case .control, .format, .lineSeparator, .paragraphSeparator:
        return "\\u{\(String(scalar.value, radix: 16, uppercase: true))}"
      default: return nil
      }
    }

    mutating func escape(_ source: String, quoted: Bool) {
      for scalar in source.unicodeScalars {
        if let escaped = Self.escape(scalar, quoted: quoted) {
          append(escaped)
        } else if count < limit {
          text.unicodeScalars.append(scalar)
          count += 1
        } else {
          truncated = true
        }
        if truncated { return }
      }
    }

    /// Compact JSON with sorted keys, written only as far as it fits.
    mutating func write(_ value: OpenCodeJSONValue, depth: Int = 0) {
      switch value {
      case .null, .bool, .number:
        append(value.compactText)
      case let .string(string):
        append("\"")
        escape(string, quoted: true)
        append("\"")
      case .array where depth >= 8, .object where depth >= 8:
        append("…")
      case let .array(items):
        append("[")
        for (index, item) in items.enumerated() {
          if truncated { return }
          if index > 0 { append(",") }
          write(item, depth: depth + 1)
        }
        append("]")
      case let .object(fields):
        append("{")
        guard !truncated else { return }
        for (index, key) in fields.keys.sorted().enumerated() {
          if truncated { return }
          if index > 0 { append(",") }
          write(.string(key), depth: depth + 1)
          append(":")
          write(fields[key] ?? .null, depth: depth + 1)
        }
        append("}")
      }
    }

    private mutating func append(_ piece: String) {
      guard !truncated else { return }
      let size = piece.unicodeScalars.count
      guard count + size <= limit else { truncated = true; return }
      text += piece
      count += size
    }
  }
}

nonisolated enum RequestTunables {
  static let labelHeight = Tunable<CGFloat>("requests.permission.labelHeight", "Action label height", default: 30, in: 20...44, step: 1)
  static let buttonRadius = Tunable<CGFloat>("requests.permission.buttonRadius", "Action corner radius", default: 14, in: 6...24, step: 1)
}

extension View {
  /// A permission action: normal height, its corners the card's family
  /// rather than a capsule.
  /// Applied inside the shared button style, so its size wins.
  func requestPermissionButtonShape() -> some View {
    controlSize(.regular)
      .buttonBorderShape(.roundedRectangle(radius: RequestTunables.buttonRadius.value))
  }
}

/// What a permission would do: the tool arguments or command as a
/// full-width band, or the file and its diff.
struct PermissionPreview: View {
  let permission: OpenCodePermissionRequest
  let command: String?
  let colorScheme: ColorScheme

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      if let preview = permission.filePreview {
        Text(preview.file)
          .font(TranscriptMetrics.codeFont)
          .foregroundStyle(.secondary)
          .textSelection(.enabled)
          .fixedSize(horizontal: false, vertical: true)
          .padding(.horizontal, RequestDockView.edge)
        DiffPreview(patch: preview.patch)
          .padding(.horizontal, RequestDockView.edge)
      } else if let arguments = PermissionArguments(permission, command: command) {
        band(Self.styled(arguments))
      } else if let command {
        band(command)
      } else if !permission.resources.isEmpty {
        band(permission.resources.joined(separator: "\n"))
      }
    }
    .padding(.vertical, 4)
  }

  /// Keys set apart from values, so a value that wraps can't pass for a row.
  private static func styled(_ arguments: PermissionArguments) -> Text {
    var result = AttributedString()
    for (index, row) in arguments.rows.enumerated() {
      if index > 0 { result += AttributedString("\n") }
      if let key = row.key {
        var label = AttributedString(key + ": ")
        label.foregroundColor = .secondary
        label.font = TranscriptMetrics.codeFont.weight(.semibold)
        result += label
      }
      result += AttributedString(row.value)
    }
    return Text(result)
  }

  private func band(_ text: String) -> some View {
    band(Text("\(Text(verbatim: "$ ").foregroundStyle(.tertiary))\(Text(verbatim: text))"))
  }

  private func band(_ text: Text) -> some View {
    text
      .font(TranscriptMetrics.codeFont)
      .foregroundStyle(.primary)
      .textSelection(.enabled)
      .fixedSize(horizontal: false, vertical: true)
      .frame(maxWidth: .infinity, alignment: .leading)
      .padding(.vertical, TranscriptBandStyle.verticalPadding)
      .padding(.horizontal, RequestDockView.edge)
      .background(Color.primary.opacity(colorScheme == .dark ? 0.035 : 0.025))
      .overlay(alignment: .top) { HairlineRule() }
      .overlay(alignment: .bottom) { HairlineRule() }
  }
}

/// A unified diff's changed lines, tinted, without the file headers.
private struct DiffPreview: View {
  let patch: String

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      ForEach(Array(Self.lines(patch).enumerated()), id: \.offset) { _, line in
        Text(line.text.isEmpty ? " " : line.text)
          .font(TranscriptMetrics.toolFont)
          .foregroundStyle(line.kind.foreground)
          .lineLimit(1)
          .truncationMode(.tail)
          .frame(maxWidth: .infinity, alignment: .leading)
          .padding(.horizontal, 6)
          .background(line.kind.fill)
          .accessibilityLabel(Text(verbatim: line.kind.spoken + String(line.text.dropFirst())))
      }
    }
    .clipShape(.rect(cornerRadius: TranscriptMetrics.controlCornerRadius))
  }

  struct Line: Equatable {
    enum Kind: Equatable {
      case added, removed, context, hunk
      var foreground: AnyShapeStyle {
        switch self {
        case .added: AnyShapeStyle(ThemePalette.diffAddedText)
        case .removed: AnyShapeStyle(ThemePalette.diffRemovedText)
        case .context: AnyShapeStyle(ThemePalette.text)
        case .hunk: AnyShapeStyle(ThemePalette.secondaryText)
        }
      }
      var fill: Color {
        switch self {
        case .added: ThemePalette.diffAddedFill
        case .removed: ThemePalette.diffRemovedFill
        case .context, .hunk: .clear
        }
      }
      var spoken: String {
        switch self {
        case .added: "Added: "
        case .removed: "Removed: "
        case .context, .hunk: ""
        }
      }
    }
    var kind: Kind
    var text: String
  }

  static func lines(_ patch: String, limit: Int = 60) -> [Line] {
    var result: [Line] = []
    for raw in patch.split(separator: "\n", omittingEmptySubsequences: false) {
      let line = String(raw)
      if line.hasPrefix("Index:") || line.hasPrefix("===") || line.hasPrefix("---") || line.hasPrefix("+++") || line.hasPrefix("\\") { continue }
      let kind: Line.Kind = line.hasPrefix("@@") ? .hunk : line.hasPrefix("+") ? .added : line.hasPrefix("-") ? .removed : .context
      if kind == .context, line.isEmpty, result.isEmpty { continue }
      result.append(Line(kind: kind, text: line))
      if result.count == limit { break }
    }
    while result.last?.kind == .context && result.last?.text.isEmpty == true { result.removeLast() }
    return result
  }
}
