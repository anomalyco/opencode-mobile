import SwiftUI

/// The full-width band slice behind one row of an expanded Used N group.
/// Expanded groups flatten their rows into first-class list items, so the
/// band's fill and its top/bottom hairlines are drawn per row while the rows
/// themselves stay independent, virtualized collection-view cells.
struct TranscriptToolBandSlice<Content: View>: View {
  var isFirst: Bool
  var isLast: Bool
  @ViewBuilder var content: () -> Content
  @Environment(\.colorScheme) private var colorScheme
  @Environment(\.displayScale) private var scale

  var body: some View {
    let hairline = 1 / scale
    VStack(spacing: 0) {
      if isFirst { HairlineRule() }
      content()
        .padding(.horizontal, TranscriptMetrics.contentGutter)
        .padding(.top, isFirst ? InlineRowMetrics.bandPadding : 0)
        .padding(.bottom, isLast ? InlineRowMetrics.bandPadding : 0)
        .frame(maxWidth: .infinity, alignment: .leading)
      if isLast { HairlineRule() }
    }
    .background(TranscriptBandStyle.fill(colorScheme))
    .padding(.horizontal, -TranscriptMetrics.contentGutter)
  }
}

/// One row of an expanded Used N group, hosted in its own collection-view
/// cell. Only this row's view observes its own disclosure box and only its
/// cell changes height when it opens or closes.
struct TranscriptToolGroupRowView: View {
  let row: InlineToolRow
  /// The row's own list item stable ID: the list animates this cell's edge.
  let entryID: String
  let isFirst: Bool
  let isLast: Bool
  let server: OpenCodeServer
  let sessionID: String?
  let directory: String?
  var subagents: [String: TranscriptSubagent] = [:]
  let onOpenFile: (AgentFileReference) -> Void
  let disclosure: TranscriptDisclosureState
  let send: (SessionFeature.Action) -> Void

  private var agentActivityScope: String { "\(server.persistenceID)|\(sessionID ?? "draft")|transcript" }

  var body: some View {
    // Pinned to the top like every transcript row: while the list animates
    // this cell's edge, the content is already laid out at its new height.
    TopAnchoredRow {
      Group {
        if isFirst {
          slice.accessibilityElement(children: .contain).accessibilityIdentifier("inline-band")
        } else {
          slice
        }
      }
      .padding(.bottom, isLast ? TranscriptMetrics.flowHalf : 0)
      .frame(maxWidth: .infinity, alignment: .leading)
      .transcriptRowActions(server: server, directory: directory, send: send, onOpenFile: onOpenFile)
      // Only a disclosure's own fade and arriving text animate inside a row.
      .transaction { if !$0.isDisclosure, !$0.isArrival { $0.animation = nil } }
    }
  }

  private var slice: some View {
    TranscriptToolBandSlice(isFirst: isFirst, isLast: isLast) {
      inlineToolRow
    }
  }

  @ViewBuilder
  private var inlineToolRow: some View {
    switch row.kind {
    case let .tool(call) where call.name == "subagent" || call.name == "task":
      // The subagent card stays a card, in the band.
      TranscriptSubagentToolView(
        call: call,
        subagents: subagents,
        agentActivityScope: agentActivityScope,
        send: send
      )
      .padding(.vertical, InlineRowMetrics.rowPadding)
    case .notice:
      InlineToolRowLabel(row: row, expanded: false)
        .accessibilityElement(children: .combine)
    case let .tool(call):
      inlineRowDisclosure(bodies: [(row.id, call)])
    case let .reads(calls):
      inlineRowDisclosure(bodies: Array(zip(row.memberIDs, calls)))
    case let .script(_, scripts):
      // Any of a script's rows opens the script: its code and what it printed.
      inlineRowDisclosure(bodies: Array(zip(row.memberIDs, scripts)))
    }
  }

  private func inlineRowDisclosure(bodies: [(String, OpenCodeToolCall)]) -> some View {
    InlineToolDisclosureRow(
      row: row,
      entryID: entryID,
      disclosure: disclosure,
      label: { expanded in InlineToolRowLabel(row: row, expanded: expanded) },
      expandedBody: {
        VStack(alignment: .leading, spacing: TranscriptMetrics.clustered) {
          ForEach(bodies, id: \.0) { id, call in
            TranscriptToolBodyView(
              id: id,
              call: call,
              entryID: entryID,
              server: server,
              directory: directory,
              onOpenFile: onOpenFile,
              disclosure: disclosure
            )
          }
        }
      }
    )
  }
}

/// The disclosure identity of one flattened Used N row. The virtualized
/// row's stable id keeps two rows with the same tool-derived row id from
/// sharing open state.
nonisolated enum InlineToolDisclosureKey {
  static func make(entryID: String, rowID: String) -> String {
    "\(entryID)#row-\(rowID)"
  }
}

/// One Code Mode row's label and expanded body, observing only its own
/// disclosure. Toggling one row doesn't touch sibling rows or their cells.
struct InlineToolDisclosureRow<Label: View, ExpandedBody: View>: View {
  let row: InlineToolRow
  let entryID: String
  let disclosure: TranscriptDisclosureState
  let label: (Bool) -> Label
  let expandedBody: () -> ExpandedBody

  init(
    row: InlineToolRow,
    entryID: String,
    disclosure: TranscriptDisclosureState,
    @ViewBuilder label: @escaping (Bool) -> Label,
    @ViewBuilder expandedBody: @escaping () -> ExpandedBody
  ) {
    self.row = row
    self.entryID = entryID
    self.disclosure = disclosure
    self.label = label
    self.expandedBody = expandedBody
  }

  var body: some View {
    let disclosureKey = InlineToolDisclosureKey.make(entryID: entryID, rowID: row.id)
    let expanded = disclosure.isToolExpanded(disclosureKey)
    return VStack(alignment: .leading, spacing: 0) {
      Button {
        disclosure.toggle(\.tools, disclosureKey, in: entryID, crossFades: true, trackMotion: false)
      } label: {
        label(expanded)
      }
      .buttonStyle(.plain)
      .accessibilityValue([row.isFailed ? "Failed" : row.isRunning ? "Running" : nil, expanded ? "Expanded" : "Collapsed"]
        .compactMap { $0 }.joined(separator: ", "))
      .accessibilityHint(expanded ? "Hide tool input and output" : "Show tool input and output")
      if expanded {
        expandedBody()
          .padding(.top, TranscriptMetrics.compact)
          .disclosedTransition()
      }
    }
  }
}

/// A regular-weight name and a muted detail; only commands are mono, and
/// only failures are marked, in red.
struct InlineToolRowLabel: View {
  let row: InlineToolRow
  let expanded: Bool
  @Environment(\.dynamicTypeSize) private var dynamicTypeSize

  var body: some View {
    HStack(alignment: .firstTextBaseline, spacing: 6) {
      Text(row.name)
        .foregroundStyle(row.isFailed ? AnyShapeStyle(.red) : AnyShapeStyle(ThemePalette.text))
        .modifier(InlineRowPulse(isActive: row.isRunning))
        .layoutPriority(1)
      if let detail = row.detail {
        Text(detail)
          .font(row.detailIsCommand ? TranscriptMetrics.toolFont : .subheadline)
          .foregroundStyle(row.isFailed ? AnyShapeStyle(.red) : AnyShapeStyle(ThemePalette.secondaryText))
          .lineLimit(expanded || dynamicTypeSize.isAccessibilitySize ? nil : 1)
      }
      if let count = row.repeatCount {
        // A script's loop: one row, counted.
        Text(verbatim: "×\(count)")
          .monospacedDigit()
          .foregroundStyle(row.isFailed ? AnyShapeStyle(.red) : AnyShapeStyle(ThemePalette.tertiaryText))
          .fixedSize()
          .accessibilityLabel("\(count) times")
      }
      if row.isDenied {
        // Denying is an answer, not a failure.
        Text("Denied").foregroundStyle(ThemePalette.secondaryText)
      }
    }
    .font(.subheadline)
    .frame(maxWidth: .infinity, alignment: .leading)
    .padding(.vertical, InlineRowMetrics.rowPadding)
    .contentShape(.rect)
  }
}

/// The subagent card shown for a `subagent`/`task` row inside a Used N group
/// or as a single tool entry.
struct TranscriptSubagentToolView: View {
  let call: OpenCodeToolCall
  var subagents: [String: TranscriptSubagent] = [:]
  let agentActivityScope: String
  let send: (SessionFeature.Action) -> Void

  var body: some View {
    let childID = call.metadata["sessionID"]?.string
    let child = childID.flatMap { subagents[$0] }
    let isKnown = child?.isKnown == true
    let name = AgentDisplayName.of(child?.agent ?? call.input.object?["agent"]?.string) ?? TranscriptNoticeKind.Source.subagent.title
    let running = call.status == .running || call.status == .streaming || child?.isRunning == true
    return Button {
      if let childID { send(.subagentTapped(childID)) }
    } label: {
      // Like the desktop card, the glyph alone says this subagent is
      // working; the session's own “Working…” line stays the main run's.
      HStack(alignment: .top, spacing: 10) {
        AgentActivityGlyph(source: .subagent(SubagentActivity(
          sessionID: childID,
          phase: call.status == .error ? .failed
            : running ? (call.status == .streaming || childID == nil ? .spawning : .running)
            : .done,
          needsInput: child?.needsInput == true
        )))
        .environment(\.agentActivityScope, agentActivityScope)
        .frame(width: 18, height: 20)
        .accessibilityHidden(true)
        VStack(alignment: .leading, spacing: TranscriptMetrics.compact) {
          Text(child?.title ?? name).font(.subheadline.weight(.medium))
          if let description = call.input.object?["description"]?.string {
            Text(description).font(.subheadline).foregroundStyle(.secondary)
              .fixedSize(horizontal: false, vertical: true)
          }
          if call.status == .error {
            Text("Failed").font(.caption.weight(.medium)).foregroundStyle(.red)
          }
        }
        Spacer(minLength: 0)
        if isKnown {
          Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
            .accessibilityHidden(true)
        }
      }
      .padding(12)
      .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
      .background(Color(.secondarySystemBackground), in: .rect(cornerRadius: TranscriptMetrics.cardCornerRadius))
      .contentShape(.rect)
    }
    .buttonStyle(.plain)
    .disabled(!isKnown)
    .accessibilityIdentifier("subagent-task")
    .accessibilityValue(call.status == .error ? "Failed" : running ? "Running" : "Completed")
    .accessibilityHint(!isKnown ? "" : "Opens the subagent’s session")
  }
}

/// The desktop app's console block: what ran (command or arguments) above
/// a hairline, then the wrapped result. Long output folds after a screenful.
struct TranscriptToolBodyView: View {
  let id: String
  let call: OpenCodeToolCall
  let entryID: String
  let server: OpenCodeServer
  let directory: String?
  let onOpenFile: (AgentFileReference) -> Void
  let disclosure: TranscriptDisclosureState

  var body: some View {
    let command = call.isShell ? call.input.object?["command"]?.string?.nonEmpty : nil
    let arguments = call.arguments
    let output = call.output.joined(separator: "\n").trimmingCharacters(in: .newlines)
    return VStack(alignment: .leading, spacing: 0) {
      if command != nil || !arguments.isEmpty {
        VStack(alignment: .leading, spacing: TranscriptMetrics.compact) {
          if let command { wrappedCode(command, style: ThemePalette.text) }
          ForEach(arguments, id: \.key) { argument in
            Text("\(Text(argument.key + "  ").foregroundStyle(ThemePalette.secondaryText))\(Text(argument.value).foregroundStyle(ThemePalette.text))")
              .font(TranscriptMetrics.toolFont)
              .textSelection(.enabled)
              .fixedSize(horizontal: false, vertical: true)
          }
        }
        .padding(TranscriptMetrics.standard)
      }
      if !output.isEmpty || (call.error != nil && (call.decline == nil || call.declineReason != nil)) {
        if command != nil || !arguments.isEmpty { Divider() }
        VStack(alignment: .leading, spacing: TranscriptMetrics.clustered) {
          if !output.isEmpty {
            // Include the virtualized row identity: several script lines can
            // share one member id, and each line toggles only its own output.
            let outputKey = "\(entryID)#\(id)-output"
            let showsAllOutput = disclosure.isToolExpanded(outputKey)
            let outputLines = output.split(separator: "\n", omittingEmptySubsequences: false).count
            wrappedCode(output, style: ThemePalette.secondaryText)
              .lineLimit(showsAllOutput ? nil : Self.foldedOutputLines)
            if outputLines > Self.foldedOutputLines {
              Button(showsAllOutput ? "Show Less" : "Show All \(outputLines) Lines") {
                disclosure.toggle(\.tools, outputKey, in: entryID, trackMotion: false)
              }
              .font(.footnote.weight(.medium))
              .buttonStyle(.plain)
              .foregroundStyle(ThemePalette.secondaryText)
              .frame(minHeight: 44)
              .contentShape(.rect)
            }
          }
          if call.decline != nil {
            if let reason = call.declineReason {
              Text(reason)
                .font(TranscriptMetrics.toolFont)
                .foregroundStyle(ThemePalette.secondaryText)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            }
          } else if let error = call.error {
            Label(error, systemImage: "exclamationmark.circle.fill")
              .font(TranscriptMetrics.toolFont)
              .foregroundStyle(.red)
              .textSelection(.enabled)
              .fixedSize(horizontal: false, vertical: true)
          }
        }
        .padding(TranscriptMetrics.standard)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(ThemePalette.userBubble.opacity(0.6))
      }
      if let file = call.fileReference, call.status != .running, call.status != .streaming {
        Divider()
        Button { onOpenFile(file) } label: {
          HStack(spacing: TranscriptMetrics.clustered) {
            Image(systemName: file.symbolName).foregroundStyle(ThemePalette.secondaryText).accessibilityHidden(true)
            Text("Open \(file.name)").foregroundStyle(ThemePalette.text).lineLimit(1).truncationMode(.middle)
            Spacer(minLength: 0)
            Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(ThemePalette.tertiaryText)
              .accessibilityHidden(true)
          }
          .font(.footnote.weight(.medium))
          .padding(.horizontal, TranscriptMetrics.standard)
          .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
          .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .transcriptDragSource(
          .agentFile(file: file, server: server, directory: directory),
          cornerRadius: TranscriptMetrics.controlCornerRadius
        )
        .accessibilityIdentifier("tool-open-file")
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .clipShape(.rect(cornerRadius: TranscriptMetrics.controlCornerRadius))
    .overlay {
      RoundedRectangle(cornerRadius: TranscriptMetrics.controlCornerRadius)
        .strokeBorder(ThemePalette.border, lineWidth: 0.5)
    }
    .padding(.trailing, TranscriptMetrics.compact)
    .padding(.bottom, TranscriptMetrics.clustered)
  }

  private static let foldedOutputLines = 16

  private func wrappedCode(_ text: String, style: Color) -> some View {
    Text(text)
      .font(TranscriptMetrics.toolFont)
      .foregroundStyle(style)
      .textSelection(.enabled)
      .fixedSize(horizontal: false, vertical: true)
      .frame(maxWidth: .infinity, alignment: .leading)
  }
}
