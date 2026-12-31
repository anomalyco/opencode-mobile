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

/// Plain-language titles, icons, and resource filtering for permission cards,
/// matching desktop's permission dock.
nonisolated enum PermissionCopy {
  static func isShell(_ action: String) -> Bool {
    let trimmed = action.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed == "shell" || trimmed == "bash"
  }

  static func title(action: String, resourceCount: Int) -> String {
    let trimmed = action.trimmingCharacters(in: .whitespacesAndNewlines)
    switch trimmed {
    case "": return "Permission required"
    case "shell", "bash": return resourceCount > 1 ? "Run these commands?" : "Run this command?"
    case "read": return resourceCount > 1 ? "Read these files?" : "Read this file?"
    case "edit": return resourceCount > 1 ? "Edit these files?" : "Edit this file?"
    case "external_directory": return "Access this external directory?"
    case "webfetch": return "Fetch this URL?"
    case "opencode_api": return "Call the OpenCode API?"
    case "websearch": return "Search the web?"
    case "glob": return "Find matching files?"
    case "grep": return "Search file contents?"
    case "skill": return "Load this skill?"
    case "question": return "Ask a question?"
    case "todowrite": return "Update the task list?"
    case "task", "subagent": return "Start this subagent?"
    default: return "Allow \(OpenCodeToolCall.displayName(for: trimmed))?"
    }
  }

  static func resourceSymbol(for action: String) -> String? {
    switch action.trimmingCharacters(in: .whitespacesAndNewlines) {
    case "read", "edit": return "doc"
    case "external_directory", "list": return "folder"
    case "webfetch", "opencode_api": return "globe"
    case "websearch", "glob", "grep": return "magnifyingglass"
    default: return nil
    }
  }

  /// Non-shell resources to show, hiding a bare `["*"]` placeholder when it
  /// does not represent a real scope (shell, external_directory, or glob).
  static func visibleResources(for permission: OpenCodePermissionRequest) -> [String] {
    let action = permission.action.trimmingCharacters(in: .whitespacesAndNewlines)
    let wildcardIsScope = isShell(action) || action == "external_directory" || action == "glob"
    if !wildcardIsScope, permission.resources == ["*"] {
      return []
    }
    return permission.resources
  }

  static func diffCounts(patch: String) -> (added: Int, removed: Int) {
    var added = 0
    var removed = 0
    for line in patch.split(separator: "\n", omittingEmptySubsequences: false) {
      if line.hasPrefix("+"), !line.hasPrefix("+++") { added += 1 }
      else if line.hasPrefix("-"), !line.hasPrefix("---") { removed += 1 }
    }
    return (added, removed)
  }

  @MainActor static func denySummary(for permission: OpenCodePermissionRequest, command: String?) -> String {
    let text = PermissionSummary(permission: permission, command: command).text
    if text.isEmpty || (text == "*" && !isShell(permission.action)) {
      return OpenCodeToolCall.displayName(for: permission.action)
    }
    return text
  }
}

/// What a permission would do: an inline diff (without repeating the filename),
/// styled MCP tool arguments, a compact shell code box, or plain resource rows.
struct PermissionPreview: View {
  let permission: OpenCodePermissionRequest
  let command: String?
  let colorScheme: ColorScheme

  static func hasContent(for permission: OpenCodePermissionRequest, command: String?) -> Bool {
    if permission.filePreview != nil { return true }
    if PermissionArguments(permission, command: command) != nil { return true }
    if PermissionCopy.isShell(permission.action) || command != nil {
      return command != nil || !permission.resources.isEmpty
    }
    return !PermissionCopy.visibleResources(for: permission).isEmpty
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 6) {
      if let preview = permission.filePreview {
        DiffPreview(patch: preview.patch)
      } else if let arguments = PermissionArguments(permission, command: command) {
        codeBox(Self.styled(arguments))
      } else if PermissionCopy.isShell(permission.action) || command != nil {
        let text = command ?? permission.resources.joined(separator: "\n")
        if !text.isEmpty {
          codeBox(Text(verbatim: text))
        }
      } else {
        let resources = PermissionCopy.visibleResources(for: permission)
        let symbol = PermissionCopy.resourceSymbol(for: permission.action)
        ForEach(Array(resources.enumerated()), id: \.offset) { _, resource in
          HStack(alignment: .firstTextBaseline, spacing: 8) {
            if let symbol {
              Image(systemName: symbol)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .frame(width: 18, alignment: .center)
                .accessibilityHidden(true)
            }
            Text(verbatim: resource)
              .font(.subheadline)
              .foregroundStyle(.primary)
              .textSelection(.enabled)
              .fixedSize(horizontal: false, vertical: true)
              .frame(maxWidth: .infinity, alignment: .leading)
          }
        }
      }
    }
    .padding(.horizontal, RequestDockView.edge)
    .padding(.vertical, 2)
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

  private func codeBox(_ text: Text) -> some View {
    text
      .font(TranscriptMetrics.codeFont)
      .foregroundStyle(.primary)
      .textSelection(.enabled)
      .fixedSize(horizontal: false, vertical: true)
      .frame(maxWidth: .infinity, alignment: .leading)
      .padding(.horizontal, 12)
      .padding(.vertical, 9)
      .background(
        Color.primary.opacity(colorScheme == .dark ? 0.06 : 0.04),
        in: .rect(cornerRadius: 10)
      )
      .overlay {
        RoundedRectangle(cornerRadius: 10, style: .continuous)
          .strokeBorder(Color.primary.opacity(colorScheme == .dark ? 0.10 : 0.08), lineWidth: 1)
          .accessibilityHidden(true)
      }
  }
}

/// Inline feedback composer replacing a permission card after tapping `Deny`,
/// matching `QuoteCommentComposer`'s vertical-rule preview and field styling.
struct PermissionDenyComposer<ErrorContent: View>: View {
  let summary: String
  let isSending: Bool
  let onCancel: () -> Void
  let onSubmit: (_ message: String?) -> Void
  @ViewBuilder var errorContent: ErrorContent

  @State private var draft = ""
  @FocusState private var isFocused: Bool

  private var trimmed: String {
    draft.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  var body: some View {
    let hasText = !trimmed.isEmpty
    VStack(alignment: .leading, spacing: 8) {
      (Text("Deny").fontWeight(.medium).foregroundStyle(.primary)
        + Text(verbatim: " · \(summary)").foregroundStyle(.secondary))
        .font(.subheadline)
        .lineLimit(1)
        .truncationMode(.tail)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.leading, 12)
        .overlay(alignment: .leading) {
          RoundedRectangle(cornerRadius: 1)
            .fill(Color(.separator))
            .frame(width: 2)
            .accessibilityHidden(true)
        }
        .accessibilityIdentifier("request-deny-preview")

      TextField("Tell OpenCode what to do differently…", text: $draft, axis: .vertical)
        .font(.body)
        .lineLimit(1...4)
        .textInputAutocapitalization(.sentences)
        .submitLabel(.send)
        .focused($isFocused)
        .onSubmit { submit() }
        .onKeyPress(.return, phases: .down) { press in
          guard !press.modifiers.contains(.shift) else { return .ignored }
          submit()
          return .handled
        }
        .onKeyPress(.escape, phases: .down) { _ in
          cancel()
          return .handled
        }
        .padding(.vertical, 4)
        .frame(maxWidth: .infinity, minHeight: 32, alignment: .leading)
        .disabled(isSending)
        .accessibilityLabel("Tell OpenCode what to do differently…")
        .accessibilityIdentifier("request-deny-field")

      errorContent

      HStack(spacing: 8) {
        Button(action: cancel) {
          Image(systemName: "xmark")
            .font(.system(size: 16, weight: .medium))
            .foregroundStyle(.secondary)
            .openCodeTapTarget()
        }
        .buttonStyle(.plain)
        .padding(.leading, -12)
        .disabled(isSending)
        .accessibilityLabel("Cancel")
        .accessibilityIdentifier("request-deny-cancel")

        Spacer(minLength: 8)

        if hasText {
          Button(action: submit) {
            submitLabel("Deny & send")
          }
          .requestPermissionButtonShape()
          .openCodePrimaryButton()
          .tint(Color(.label))
          .foregroundStyle(Color(.systemBackground))
          .disabled(isSending)
          .accessibilityIdentifier("request-deny-submit")
        } else {
          Button(action: submit) {
            submitLabel("Deny")
          }
          .requestPermissionButtonShape()
          .openCodeSecondaryButton()
          .disabled(isSending)
          .accessibilityIdentifier("request-deny-submit")
        }
      }
      .dynamicTypeSize(...DynamicTypeSize.accessibility1)
    }
    .padding(.top, 14)
    .padding(.bottom, 12)
    .onAppear {
      isFocused = true
      Task { @MainActor in isFocused = true }
    }
  }

  private func submitLabel(_ title: String) -> some View {
    ZStack {
      Text(title)
        .font(.subheadline.weight(.semibold))
        .lineLimit(1)
        .opacity(isSending ? 0 : 1) // tap-target: ok label inside the disabled button while ProgressView shows
      if isSending {
        ProgressView()
          .controlSize(.small)
          .accessibilityLabel("Sending")
      }
    }
    .padding(.horizontal, 8)
    .frame(minWidth: 56, minHeight: 26)
  }

  private func cancel() {
    guard !isSending else { return }
    isFocused = false
    onCancel()
  }

  private func submit() {
    guard !isSending else { return }
    isFocused = false
    onSubmit(trimmed.isEmpty ? nil : trimmed)
  }
}

/// Unified, borderless one-line notice shown directly above the stationary
/// composer dock after `Allow` saves a permission rule.
struct PermissionAllowNoticeLine: View {
  static let height: CGFloat = 28

  let notice: PermissionAllowNotice
  var trailingClearance: CGFloat = 0
  let onUndo: () -> Void

  @Environment(\.accessibilityReduceMotion) private var reducedMotion

  var body: some View {
    HStack(spacing: 6) {
      switch notice.phase {
      case .active:
        Image(systemName: "checkmark.shield")
          .font(.footnote)
          .foregroundStyle(.secondary)
          .accessibilityHidden(true)
        Text("Always allowed \(notice.actionLabel)")
          .font(.footnote)
          .foregroundStyle(.secondary)
          .lineLimit(1)
          .truncationMode(.tail)
        Text("·")
          .font(.footnote)
          .foregroundStyle(.tertiary)
          .accessibilityHidden(true)
        Button(action: onUndo) {
          Text("Only once")
            .font(.footnote.weight(.medium))
            .foregroundStyle(Color.accentColor)
            .lineLimit(1)
            .openCodeTapTarget(lowered: -2)
        }
        .buttonStyle(.plain)
        .padding(.vertical, -8)
        .accessibilityIdentifier("permission-undo-only-once")
        if !reducedMotion {
          PermissionNoticeDrainBar()
            .id(notice.requestID)
            .padding(.leading, 2)
            .accessibilityHidden(true)
        }
      case .undoing:
        ProgressView()
          .controlSize(.mini)
        Text("Always allowed \(notice.actionLabel)")
          .font(.footnote)
          .foregroundStyle(.secondary)
          .lineLimit(1)
      case .undone:
        Image(systemName: "checkmark")
          .font(.footnote.weight(.semibold))
          .foregroundStyle(.green)
          .accessibilityHidden(true)
        Text("Allowed once only")
          .font(.footnote)
          .foregroundStyle(.secondary)
          .lineLimit(1)
      case .failed:
        Image(systemName: "exclamationmark.triangle")
          .font(.footnote)
          .foregroundStyle(.orange)
          .accessibilityHidden(true)
        Text("Couldn’t remove saved rule")
          .font(.footnote)
          .foregroundStyle(.secondary)
          .lineLimit(1)
      }
      Spacer(minLength: 0)
    }
    .frame(maxWidth: .infinity, minHeight: Self.height, maxHeight: Self.height, alignment: .leading)
    .padding(.leading, ComposerTunables.horizontalMargin.value + 6)
    .padding(.trailing, ComposerTunables.horizontalMargin.value + 6 + trailingClearance)
    .animation(Motion.swap.animation(reduceMotion: reducedMotion), value: notice.phase)
    .accessibilityElement(children: .contain)
    .accessibilityIdentifier("permission-allow-notice")
  }
}

/// Subtle 1 pt hairline draining over the 5 s undo window.
private struct PermissionNoticeDrainBar: View {
  @State private var remaining: CGFloat = 1

  var body: some View {
    ZStack(alignment: .leading) {
      Capsule()
        .fill(Color.primary.opacity(0.14))
      Capsule()
        .fill(Color.accentColor.opacity(0.75))
        .scaleEffect(x: remaining, y: 1, anchor: .leading)
    }
    .frame(width: 28, height: 1)
    .onAppear {
      remaining = 1
      // motion-allow: linear-on-spatial -- countdown progress bar tracks real elapsed seconds
      // motion-allow: literal-timing -- matches PermissionAllowNotice.activeDuration (5 s)
      withAnimation(.linear(duration: 5)) {
        remaining = 0
      }
    }
  }
}

/// Seamless vertical canvas fade behind `PermissionAllowNoticeLine` and the
/// dock below it so scrolled-up transcript text never shows a seam or peeks.
struct PermissionAllowNoticeFade: View {
  var body: some View {
    VStack(spacing: 0) {
      LinearGradient(
        stops: [
          .init(color: ThemePalette.canvas.opacity(0), location: 0),
          .init(color: ThemePalette.canvas.opacity(0.72), location: 0.55),
          .init(color: ThemePalette.canvas.opacity(0.98), location: 0.88),
          .init(color: ThemePalette.canvas, location: 1),
        ],
        startPoint: .top,
        endPoint: .bottom
      )
      .frame(height: 36)
      ThemePalette.canvas
    }
    .padding(.top, -32)
    .ignoresSafeArea(edges: [.horizontal, .bottom])
    .allowsHitTesting(false)
    .accessibilityHidden(true)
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
