import ComposableArchitecture
import SwiftUI
import UIKit

/// The background-work capsule's place in the composer pill row: its size,
/// invisible. The capsule itself is drawn, and tapped, in the presentation's
/// glass container above, where its glass can morph into the panel's.
struct BackgroundWorkCapsuleSpace: View {
  let agents: Int
  let shells: Int
  var scripts = 0
  var fit = CapsuleFit.full

  var body: some View {
    BackgroundWorkCapsuleLabel(agents: agents, shells: shells, scripts: scripts, fit: fit) { Color.clear.frame(height: 18) }
      .environment(\.isRollingNumberSizingOnly, true)
      .padding(.vertical, BackgroundWorkMotion.capsuleInset)
      .hidden()
      .accessibilityHidden(true)
  }
}

/// The capsule's glyph and counts, laid out like a composer pill's.
struct BackgroundWorkCapsuleLabel<Leading: View>: View {
  let agents: Int
  let shells: Int
  var scripts = 0
  let fit: CapsuleFit
  @ViewBuilder let leading: Leading

  var body: some View {
    CapsuleLabel(glyphWidth: glyphWidth) {
      leading
    } words: {
      BackgroundWorkCounts(agents: agents, shells: shells, scripts: scripts, fit: fit)
    }
  }

  /// One 18 pt disc, or the orb and the shell disc side by side.
  private var glyphWidth: CGFloat {
    let isShort = BackgroundWorkCounts.isShort(agents: agents, shells: shells, scripts: scripts, fit: fit)
    return agents > 0 && shells > 0 && !isShort ? 36 + BackgroundWorkTunables.pairGap.value : 18
  }
}

/// “1 subagent · 2 shells”, or “3 background” and then “3” where the row is
/// short of room, animated where it stands as the counts change:
/// digits roll, a plural’s “s”, a group, or the dot between groups opens or
/// closes its own width on the glass’s spring while it fades and blurs, and
/// the rest slides over with the glass. Nothing is inserted or removed, so
/// nothing appears ahead of the words around it or slides across another.
/// Under Reduce Motion the words cross-fade. Never compressed.
struct BackgroundWorkCounts: View {
  let agents: Int
  let shells: Int
  let scripts: Int
  let fit: CapsuleFit
  /// What a group last counted, shown while it closes.
  @State private var lastAgents: Int
  @State private var lastShells: Int
  @State private var lastScripts: Int
  @Environment(\.accessibilityReduceMotion) private var reducedMotion

  init(agents: Int, shells: Int, scripts: Int, fit: CapsuleFit) {
    self.agents = agents
    self.shells = shells
    self.scripts = scripts
    self.fit = fit
    _lastAgents = State(initialValue: max(1, agents))
    _lastShells = State(initialValue: max(1, shells))
    _lastScripts = State(initialValue: max(1, scripts))
  }

  /// One kind of work keeps its own words beside the other capsules: “2 shells” is shorter.
  static func isShort(agents: Int, shells: Int, scripts: Int, fit: CapsuleFit) -> Bool {
    if fit == .full { return false }
    if fit == .shortest { return true }
    var kinds = 0
    if agents > 0 { kinds += 1 }
    if shells > 0 { kinds += 1 }
    if scripts > 0 { kinds += 1 }
    return kinds > 1
  }

  var body: some View {
    let isShort = Self.isShort(agents: agents, shells: shells, scripts: scripts, fit: fit)
    let total = agents + shells + scripts
    Group {
      if reducedMotion {
        Text(
          isShort
            ? (fit == .shortest ? "\(total)" : "\(total) background")
            : BackgroundWorkPanel.summary(agents: agents, shells: shells, scripts: scripts)
        )
        .contentTransition(.opacity)
      } else {
        HStack(alignment: .firstTextBaseline, spacing: 0) {
          HStack(alignment: .firstTextBaseline, spacing: 0) {
            RollingNumber(total, font: .textStyle(.subheadline, weight: .medium, monospacedDigits: true))
            Text(verbatim: " background").opens(fit != .shortest)
          }
          .geometryGroup()
          .opens(isShort)
          group(agents > 0 ? agents : lastAgents, "subagent").opens(!isShort && agents > 0)
          Text(verbatim: " · ").opens(!isShort && agents > 0 && scripts > 0)
          group(scripts > 0 ? scripts : lastScripts, "script").opens(!isShort && scripts > 0)
          Text(verbatim: " · ").opens(!isShort && shells > 0 && (agents > 0 || scripts > 0))
          group(shells > 0 ? shells : lastShells, "shell").opens(!isShort && shells > 0)
        }
      }
    }
    // Tabular digits: a rolling count keeps its width, so its noun holds still.
    .font(.subheadline.weight(.medium).monospacedDigit())
    .lineLimit(1)
    .fixedSize()
    .onChange(of: agents) { _, count in if count > 0 { lastAgents = count } }
    .onChange(of: shells) { _, count in if count > 0 { lastShells = count } }
    .onChange(of: scripts) { _, count in if count > 0 { lastScripts = count } }
  }

  private func group(_ count: Int, _ noun: String) -> some View {
    HStack(alignment: .firstTextBaseline, spacing: 0) {
      RollingNumber(
        count,
        font: .textStyle(.subheadline, weight: .medium, monospacedDigits: true)
      )
      Text(verbatim: " " + noun)
      Text(verbatim: "s").opens(count != 1)
    }
    // Moves as one, its digit included: a view whose content transitions
    // otherwise draws at its new place at once.
    .geometryGroup()
  }
}

/// Opens to its own width or closes to none, clipped to it, fading and
/// blurring as it goes: quickly out, so what the clip crosses is already
/// faint, and in a little behind the opening.
private struct Opening: ViewModifier {
  let isOpen: Bool

  func body(content: Content) -> some View {
    content
      .fixedSize()
      .animation(Motion.swap.animation(isOpen ? .enter : .exit, reduceMotion: false)) {
        $0.blur(radius: isOpen ? 0 : 3).opacity(isOpen ? 1 : 0)
      }
      .frame(width: isOpen ? nil : 0, alignment: .leading)
      // Only the width clips, never the line's blur or descenders, and on
      // the move its edge is soft; at rest, open, nothing fades.
      .mask(alignment: .leading) {
        HStack(spacing: 0) {
          Rectangle()
          LinearGradient(colors: [.black, .clear], startPoint: .leading, endPoint: .trailing)
            .frame(width: isOpen ? 0 : 12)
        }
        .padding(.vertical, -10)
      }
      .accessibilityHidden(!isOpen)
  }
}

extension View {
  /// Shows or hides in place, by opening or closing its own width.
  func opens(_ isOpen: Bool) -> some View {
    modifier(Opening(isOpen: isOpen))
  }
}

/// The capsule's glyph: its most telling subagent's orb, the shell glyph
/// driven by its shells' combined output, or both side by side. Both are the
/// same disc, placed alike (Kit, Oct 19: "so they're both circles"). Scripts
/// alone show the plain busy orb, as the desktop's chip does; their rows keep `</>`.
struct BackgroundWorkGlyph: View {
  let agents: [OpenCodeSession]
  let shells: [OpenCodeShell]
  var hasScripts = false
  let waiting: Set<String>
  let probe: ShellGlyphProbe?
  /// The session isn't drawn (`DrawnProbe`): both hold still and the shell probe stops.
  var isPaused = false

  var body: some View {
    // Swapped in place as subagents come and go, like the words beside it.
    HStack(spacing: BackgroundWorkTunables.pairGap.value) {
      if !agents.isEmpty {
        AgentActivityGlyph(source: .summary(agents: agents, shells: [], waiting: waiting), isPaused: isPaused)
          .motionSwapTransition()
      } else if shells.isEmpty, hasScripts {
        AgentActivityGlyph(source: .running, isPaused: isPaused)
          .motionSwapTransition()
      }
      if !shells.isEmpty {
        ShellGlyph(
          shellIDs: shells.map(\.id), key: "capsule|" + shells.map(\.id).joined(separator: ","),
          probe: probe, isPaused: isPaused
        )
        .motionSwapTransition()
      }
    }
    // The disc's dot field sits a little high in its frame: dropped, it is
    // concentric with the capsule's end (OC-477).
    .offset(y: BackgroundWorkTunables.orbGlyphNudgeY.value)
  }

}

/// What the background-work capsule shows, never empty.
private struct BackgroundWork {
  let agents: [OpenCodeSession]
  let parents: [String: String]
  let shells: [OpenCodeShell]
  let scripts: [BackgroundScript]

  init?(_ state: StoreOf<SessionFeature>) {
    guard state.hasBackgroundWork else { return nil }
    agents = state.activeSubagents
    parents = state.familyParents
    shells = state.backgroundShells
    scripts = state.backgroundScripts
  }
}

/// Background work's capsule and panel, drawn in the capsule layer.
struct BackgroundWorkCapsule: View {
  let store: StoreOf<SessionFeature>
  let context: CapsuleContext

  var body: some View {
    CapsulePresentation(
      .backgroundWork, store: store, context: context,
      value: { BackgroundWork(store) },
      summary: { BackgroundWorkPanel.summary(agents: $0.agents.count, shells: $0.shells.count, scripts: $0.scripts.count) },
      hint: "Shows running subagents, shells and scripts",
      identifier: "background-activity",
      estimatedHeight: { BackgroundWorkPanel.estimatedHeight(agents: $0.agents, shells: $0.shells, scripts: $0.scripts) }
    ) { work, isPaused in
      let isShort = BackgroundWorkCounts.isShort(
        agents: work.agents.count, shells: work.shells.count, scripts: work.scripts.count, fit: context.fit
      )
      BackgroundWorkCapsuleLabel(
        agents: work.agents.count, shells: work.shells.count, scripts: work.scripts.count, fit: context.fit
      ) {
        BackgroundWorkGlyph(
          // Short, it has room for one: the orb while a subagent runs.
          agents: work.agents, shells: isShort && !work.agents.isEmpty ? [] : work.shells, hasScripts: !work.scripts.isEmpty,
          waiting: store.waitingSessionIDs, probe: store.shellGlyphProbe, isPaused: isPaused
        )
      }
    } panel: { work, panel in
      BackgroundWorkPanel(
        agents: work.agents,
        parents: work.parents,
        waitingSessionIDs: store.waitingSessionIDs,
        shells: work.shells,
        scripts: work.scripts,
        probe: store.shellGlyphProbe,
        maxHeight: panel.maxHeight,
        isLive: panel.isLive,
        isScrollable: panel.isScrollable,
        onScrollOffset: panel.onScrollOffset,
        onContentHeight: panel.onContentHeight,
        onOpenSubagent: { id in
          panel.act {
            panel.dismiss()
            store.send(.subagentTapped(id))
          }
        },
        onOpenShell: { id in
          panel.act {
            panel.dismiss()
            store.send(.shellOutputTapped(id))
          }
        },
        onStopSubagent: { id in panel.act { store.send(.stopSubagentTapped(id)) } },
        onStopScript: { id in panel.act { store.send(.stopScriptTapped(id)) } },
        stoppingIDs: store.stoppingIDs
      )
    }
  }
}

/// Running subagents and background shells, full width so titles never wrap.
/// The presentation supplies its glass and frame.
struct BackgroundWorkPanel: View {
  let agents: [OpenCodeSession]
  /// Known `childID -> parentID` links across the session family, so a nested
  /// subagent still attaches to its nearest listed ancestor if an intermediate
  /// parent is idle and unlisted.
  var parents: [String: String] = [:]
  var waitingSessionIDs: Set<String> = []
  let shells: [OpenCodeShell]
  var scripts: [BackgroundScript] = []
  var probe: ShellGlyphProbe? = nil
  let maxHeight: CGFloat
  /// The orbs, shell glyphs and clocks run. The hidden copy measured while
  /// the capsule shows holds still.
  var isLive = true
  var isScrollable = false
  var onScrollOffset: (CGFloat) -> Void = { _ in }
  let onContentHeight: (CGFloat) -> Void
  let onOpenSubagent: (String) -> Void
  let onOpenShell: (String) -> Void
  var onStopSubagent: ((String) -> Void)? = nil
  var onStopScript: ((String) -> Void)? = nil
  /// Scripts and subagents whose Stop is on its way.
  var stoppingIDs: Set<String> = []
  @State private var scrollOffset: CGFloat = 0

  /// A script's glyph: the desktop's `code` icon (`</>`).
  static let scriptSymbol = "chevron.left.forwardslash.chevron.right"

  /// “1 subagent · 1 script · 2 shells”, as the capsule reads.
  static func summary(agents: Int, shells: Int, scripts: Int = 0) -> String {
    [
      agents == 0 ? nil : (agents == 1 ? "1 subagent" : "\(agents) subagents"),
      scripts == 0 ? nil : (scripts == 1 ? "1 script" : "\(scripts) scripts"),
      shells == 0 ? nil : (shells == 1 ? "1 shell" : "\(shells) shells"),
    ].compactMap { $0 }.joined(separator: " · ")
  }

  /// Before the first measurement: rows, headers, and padding.
  static func estimatedHeight(agents: [OpenCodeSession], shells: [OpenCodeShell], scripts: [BackgroundScript] = []) -> CGFloat {
    CGFloat(agents.count + shells.count + scripts.count) * 48
      + (agents.isEmpty ? 0 : 30) + (shells.isEmpty ? 0 : 30) + (scripts.isEmpty ? 0 : 30) + 20
  }

  var body: some View {
    if !isLive && !isScrollable {
      rows
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { onContentHeight($0) }
    } else {
      ScrollView {
        rows
          .offset(y: scrollOffset < 0 ? scrollOffset : 0)
          .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { onContentHeight($0) }
      }
      .scrollDisabled(!isScrollable)
      .scrollBounceBehavior(.basedOnSize)
      .onScrollGeometryChange(for: CGFloat.self) {
        $0.contentOffset.y + $0.contentInsets.top
      } action: { _, offset in
        scrollOffset = offset
        if isLive { onScrollOffset(offset) }
      }
    }
  }

  private var rows: some View {
    VStack(alignment: .leading, spacing: 0) {
      if !agents.isEmpty {
        sectionHeader("Subagents")
        ForEach(SubagentTree.rows(from: agents, parents: parents)) { row in
          let agent = row.session
          BackgroundWorkRow(
            title: agent.title,
            identifier: "background-subagent-\(agent.id)",
            tree: row,
            accessibilityHint: row.parentTitle.map { "Subagent of \($0). Opens the subagent’s session" }
              ?? "Opens the subagent’s session",
            onTap: { onOpenSubagent(agent.id) },
            stopLabel: "Stop Subagent",
            stopIdentifier: "background-subagent-stop-\(agent.id)",
            isStopping: stoppingIDs.contains(agent.id),
            onStop: onStopSubagent.map { stop in { stop(agent.id) } }
          ) {
            AgentActivityGlyph(source: .subagent(SubagentActivity(
              sessionID: agent.id, phase: .running, needsInput: waitingSessionIDs.contains(agent.id)
            )), isPaused: !isLive)
          }
        }
      }
      if !agents.isEmpty && !scripts.isEmpty {
        Divider().padding(.horizontal, 20).padding(.vertical, 6)
      }
      if !scripts.isEmpty {
        sectionHeader("Scripts")
        // A script has nowhere to open; its row only stops it.
        ForEach(scripts) { script in
          BackgroundWorkRow(
            title: script.title,
            identifier: "background-script-\(script.id)",
            isCommand: true,
            truncatesTail: true,
            startedAt: script.startedAt,
            isLive: isLive,
            accessibilityHint: "",
            onTap: nil,
            stopLabel: "Stop Script",
            stopIdentifier: "background-script-stop-\(script.id)",
            isStopping: stoppingIDs.contains(script.id),
            onStop: onStopScript.map { stop in { stop(script.id) } }
          ) {
            Image(systemName: Self.scriptSymbol)
          }
        }
      }
      if !shells.isEmpty && !(agents.isEmpty && scripts.isEmpty) {
        Divider().padding(.horizontal, 20).padding(.vertical, 6)
      }
      if !shells.isEmpty {
        sectionHeader("Shells")
        ForEach(shells) { shell in
          BackgroundWorkRow(
            title: shell.title,
            identifier: "background-shell-\(shell.id)",
            isCommand: true,
            startedAt: shell.startedAt,
            isLive: isLive,
            accessibilityHint: "Shows the shell’s output",
            onTap: { onOpenShell(shell.id) }
          ) {
            ShellGlyph(shellIDs: [shell.id], probe: probe, isPaused: !isLive)
          }
        }
      }
    }
    .padding(.vertical, 10)
  }

  private func sectionHeader(_ title: String) -> some View {
    Text(title)
      .font(.footnote.weight(.semibold))
      .foregroundStyle(.secondary)
      .padding(.horizontal, 20)
      .padding(.top, 6)
      .padding(.bottom, 2)
      .accessibilityAddTraits(.isHeader)
  }
}

/// One running subagent placed in depth-first hierarchy order for `BackgroundWorkPanel`.
nonisolated struct SubagentTreeRow: Equatable, Identifiable, Sendable {
  /// Visual indentation stops here so deeply nested titles stay readable on a phone.
  static let maxVisualDepth = 4

  let session: OpenCodeSession
  /// Nesting depth among listed subagents (0 for top-level rows under the open session).
  let depth: Int
  /// Title of the nearest listed ancestor, for VoiceOver context on nested rows.
  let parentTitle: String?
  /// For each ancestor rail column `0..<max(0, visualDepth - 1)`, whether a later
  /// row still attaches to that column below this row.
  let ancestorContinues: [Bool]
  /// Whether a later row shares this row's branch column, extending the rail past its elbow.
  let hasFollowingSibling: Bool
  /// Whether the next row sits one visible level deeper directly beneath this row's orb.
  let hasVisibleChildren: Bool

  var id: String { session.id }
  var visualDepth: Int { min(depth, Self.maxVisualDepth) }
  var drawsGuides: Bool { visualDepth > 0 || hasVisibleChildren }
}

/// Orders running subagents depth-first beneath their nearest listed ancestor,
/// preserving the input order among siblings (matching desktop's activity list).
nonisolated enum SubagentTree {
  static func rows(from agents: [OpenCodeSession], parents: [String: String] = [:]) -> [SubagentTreeRow] {
    guard !agents.isEmpty else { return [] }
    var seenInput: Set<String> = []
    let unique = agents.filter { seenInput.insert($0.id).inserted }
    let listedIDs = Set(unique.map(\.id))

    func nearestListedParent(of agent: OpenCodeSession) -> String? {
      var current = agent.parentID ?? parents[agent.id]
      var visited: Set<String> = [agent.id]
      while let candidate = current, visited.insert(candidate).inserted {
        if listedIDs.contains(candidate) { return candidate }
        current = parents[candidate]
      }
      return nil
    }

    var roots: [OpenCodeSession] = []
    var childrenByParent: [String: [OpenCodeSession]] = [:]
    for agent in unique {
      if let parentID = nearestListedParent(of: agent) {
        childrenByParent[parentID, default: []].append(agent)
      } else {
        roots.append(agent)
      }
    }

    if childrenByParent.isEmpty {
      return unique.map {
        SubagentTreeRow(
          session: $0, depth: 0, parentTitle: nil,
          ancestorContinues: [], hasFollowingSibling: false, hasVisibleChildren: false
        )
      }
    }

    var ordered: [(session: OpenCodeSession, depth: Int, parentTitle: String?)] = []
    ordered.reserveCapacity(unique.count)
    var visited: Set<String> = []

    func visit(_ agent: OpenCodeSession, depth: Int, parentTitle: String?) {
      guard visited.insert(agent.id).inserted else { return }
      ordered.append((agent, depth, parentTitle))
      for child in childrenByParent[agent.id] ?? [] {
        visit(child, depth: depth + 1, parentTitle: agent.title)
      }
    }

    for root in roots { visit(root, depth: 0, parentTitle: nil) }
    // Keep every subagent visible even if malformed parent links form a cycle.
    for agent in unique where !visited.contains(agent.id) {
      visit(agent, depth: 0, parentTitle: nil)
    }

    let visualDepths = ordered.map { min($0.depth, SubagentTreeRow.maxVisualDepth) }
    return ordered.indices.map { index in
      let entry = ordered[index]
      let visualDepth = visualDepths[index]
      let hasVisibleChildren = index + 1 < visualDepths.count && visualDepths[index + 1] == visualDepth + 1
      func continuesBelow(column: Int) -> Bool {
        var next = index + 1
        while next < visualDepths.count, visualDepths[next] > column {
          if visualDepths[next] == column + 1 { return true }
          next += 1
        }
        return false
      }
      let ancestorContinues = visualDepth > 1 ? (0..<(visualDepth - 1)).map(continuesBelow) : []
      let hasFollowingSibling = visualDepth > 0 && continuesBelow(column: visualDepth - 1)
      return SubagentTreeRow(
        session: entry.session,
        depth: entry.depth,
        parentTitle: entry.parentTitle,
        ancestorContinues: ancestorContinues,
        hasFollowingSibling: hasFollowingSibling,
        hasVisibleChildren: hasVisibleChildren
      )
    }
  }
}

/// Curved hairline rails linking nested subagents beneath their parent's orb.
/// Drawn as one opaque `Path` inside a clipped `Canvas` with opacity applied to
/// the layer, so elbow junctions and row boundaries never compound alpha over
/// Liquid Glass.
private struct SubagentTreeGuides: View {
  static let leadingInset: CGFloat = 20
  static let glyphWidth: CGFloat = 20
  static let indentStep: CGFloat = 22
  static let lineWidth: CGFloat = 1
  static let cornerRadius: CGFloat = 5.5
  /// Leaves ~4.5 pt clear before the child's 16 pt orb disc (22 − 8 − 9.5).
  static let armLength: CGFloat = 9.5
  /// Starts 6 pt below the parent's 16 pt orb disc (8 + 6), matching desktop's gap.
  static let stemTopOffset: CGFloat = 14

  let row: SubagentTreeRow
  @Environment(\.colorSchemeContrast) private var contrast
  @Environment(\.displayScale) private var displayScale

  var body: some View {
    let width = Self.leadingInset + CGFloat(row.visualDepth) * Self.indentStep + Self.glyphWidth
    Canvas { context, size in
      let scale = max(displayScale, 1)
      let pixelWidth = max(1, (Self.lineWidth * scale).rounded())
      let strokeWidth = pixelWidth / scale
      // Match `AgentActivityOrb.pack`'s `.rounded(.down)` grid origin so the
      // 1 pt rail lands on the exact center dot column and row of the 7 × 7 orb.
      let half = pixelWidth / 2
      let snap: (CGFloat) -> CGFloat = { value in
        ((value * scale - half).rounded(.down) + half) / scale
      }
      let trunkX: (Int) -> CGFloat = { column in
        snap(Self.leadingInset + Self.glyphWidth / 2 + CGFloat(column) * Self.indentStep)
      }
      let midY = snap(size.height / 2)
      // Extend boundary-crossing rails past the clipped Canvas edge so they meet
      // the adjacent row flat while free endpoints keep round caps.
      let bleed = strokeWidth
      var path = Path()

      for (column, continues) in row.ancestorContinues.enumerated() where continues {
        let x = trunkX(column)
        path.move(to: CGPoint(x: x, y: -bleed))
        path.addLine(to: CGPoint(x: x, y: size.height + bleed))
      }

      let depth = row.visualDepth
      if depth > 0 {
        let x = trunkX(depth - 1)
        let armEnd = x + Self.armLength
        let radius = min(Self.cornerRadius, Self.armLength, max(0, midY))
        if row.hasFollowingSibling {
          path.move(to: CGPoint(x: x, y: -bleed))
          path.addLine(to: CGPoint(x: x, y: size.height + bleed))
          path.move(to: CGPoint(x: x, y: midY - radius))
        } else {
          path.move(to: CGPoint(x: x, y: -bleed))
          path.addLine(to: CGPoint(x: x, y: midY - radius))
        }
        path.addArc(
          tangent1End: CGPoint(x: x, y: midY),
          tangent2End: CGPoint(x: armEnd, y: midY),
          radius: radius
        )
        path.addLine(to: CGPoint(x: armEnd, y: midY))
      }

      if row.hasVisibleChildren {
        let x = trunkX(depth)
        let stemTop = midY + Self.stemTopOffset
        if stemTop < size.height {
          path.move(to: CGPoint(x: x, y: stemTop))
          path.addLine(to: CGPoint(x: x, y: size.height + bleed))
        }
      }

      context.stroke(
        path,
        with: .color(.primary),
        style: StrokeStyle(lineWidth: strokeWidth, lineCap: .round, lineJoin: .round)
      )
    }
    .frame(width: width)
    .clipped()
    .opacity(contrast == .increased ? 0.45 : 0.24)
    .flipsForRightToLeftLayoutDirection(true)
    .allowsHitTesting(false)
    .accessibilityHidden(true)
  }
}

private struct BackgroundWorkRow<Leading: View>: View {
  let title: String
  /// The row's own identifier, on its open button (or its content).
  let identifier: String
  var tree: SubagentTreeRow? = nil
  var isCommand = false
  /// A script's first line reads from its start; a command keeps both ends.
  var truncatesTail = false
  var startedAt: Date? = nil
  var isLive = true
  let accessibilityHint: String
  /// Nil: the row has nowhere to open.
  let onTap: (() -> Void)?
  /// “Stop Script”: VoiceOver adds the row's title.
  var stopLabel = ""
  var stopIdentifier = ""
  var isStopping = false
  /// A separate button at the row's end, so a tap on it never opens the row.
  var onStop: (() -> Void)? = nil
  @ViewBuilder let leading: Leading

  var body: some View {
    HStack(spacing: 0) {
      if let onTap {
        Button(action: onTap) { content }
          .buttonStyle(BackgroundWorkRowStyle(trailingInset: onStop == nil ? 8 : -Self.stopWidth + 8))
          .accessibilityLabel(title)
          .accessibilityHint(accessibilityHint)
          .modifier(StopAction(onStop: isStopping ? nil : onStop))
          .accessibilityIdentifier(identifier)
      } else {
        content
          .accessibilityElement(children: .ignore)
          .accessibilityLabel(title)
          .modifier(StopAction(onStop: isStopping ? nil : onStop))
          .accessibilityIdentifier(identifier)
      }
      if let onStop {
        Button(action: onStop) {
          Group {
            if isStopping {
              ProgressView().controlSize(.small)
            } else {
              Image(systemName: "stop.circle")
                .font(.body)
                .foregroundStyle(.secondary)
            }
          }
          .openCodeTapTarget()
        }
        .buttonStyle(.plain)
        .disabled(isStopping)
        .padding(.trailing, 8)
        .accessibilityLabel("\(stopLabel), \(title)")
        .accessibilityValue(isStopping ? "Stopping…" : "")
        .accessibilityIdentifier(stopIdentifier)
      }
    }
    .overlay(alignment: .leading) {
      if let tree, tree.drawsGuides {
        SubagentTreeGuides(row: tree)
      }
    }
  }

  /// The Stop button and its trailing margin.
  static var stopWidth: CGFloat { 44 + 8 }

  private var content: some View {
    HStack(spacing: 12) {
      leading
        .font(.subheadline)
        // A concrete color: the glyph's Canvas can't resolve hierarchical styles.
        .foregroundStyle(Color.secondary)
        .frame(width: SubagentTreeGuides.glyphWidth)
        .accessibilityHidden(true)
      Text(title)
        .font(isCommand ? TranscriptMetrics.codeFont : .body)
        .lineLimit(1)
        .truncationMode(isCommand && !truncatesTail ? .middle : .tail)
        .frame(maxWidth: .infinity, alignment: .leading)
      if let startedAt {
        ShellElapsedTime(since: startedAt, isPaused: !isLive)
          .font(.subheadline.monospacedDigit())
          .foregroundStyle(.secondary)
      }
      if onTap != nil {
        Image(systemName: "chevron.right")
          .font(.footnote.weight(.semibold))
          .foregroundStyle(.tertiary)
          .accessibilityHidden(true)
      }
    }
    .padding(.leading, SubagentTreeGuides.leadingInset + CGFloat(tree?.visualDepth ?? 0) * SubagentTreeGuides.indentStep)
    .padding(.trailing, onStop == nil ? 20 : 4)
    .frame(minHeight: 48)
    .contentShape(.rect)
  }
}

/// A pressed row lifts a soft highlight inset from the panel's edges.
/// `trailingInset`: negative reaches under the row's Stop to the same inset.
private struct BackgroundWorkRowStyle: ButtonStyle {
  var trailingInset: CGFloat = 8

  func makeBody(configuration: Configuration) -> some View {
    configuration.label
      .background {
        RoundedRectangle(cornerRadius: 16, style: .continuous)
          .fill(Color.primary.opacity(configuration.isPressed ? 0.08 : 0))
          .padding(.leading, 8)
          .padding(.trailing, trailingInset)
      }
  }
}

/// VoiceOver's Stop on a row, beside its own button.
private struct StopAction: ViewModifier {
  let onStop: (() -> Void)?

  func body(content: Content) -> some View {
    if let onStop {
      content.accessibilityAction(named: "Stop", onStop)
    } else {
      content
    }
  }
}

/// Reports whether UIKit draws this spot with no screen over it, as the
/// transcript's `TranscriptTimelineGate` does for its cells: false once the
/// page stack hides a covered page at rest, Catch Up fades the live card
/// out, or Settings covers Home (`ScreenCoveredTrait`). True again the moment
/// it's uncovered, so a back swipe sees it moving.
struct DrawnProbe: UIViewRepresentable {
  let onChange: (Bool) -> Void

  func makeUIView(context: Context) -> ProbeView {
    let view = ProbeView()
    view.onChange = onChange
    return view
  }

  func updateUIView(_ view: ProbeView, context: Context) {
    view.onChange = onChange
  }

  final class ProbeView: UIView {
    nonisolated deinit {}  // swiftlang/swift#88036; see ConnectionMonitor
    var onChange: ((Bool) -> Void)?
    private(set) var isDrawn: Bool?
    private lazy var visibility = ViewVisibilityObserver { [weak self] in self?.report() }

    override init(frame: CGRect) {
      super.init(frame: frame)
      isUserInteractionEnabled = false
      isAccessibilityElement = false
      registerForTraitChanges([ScreenCoveredTrait.self]) { (self: Self, _) in self.report() }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func didMoveToWindow() {
      super.didMoveToWindow()
      moved()
    }

    override func didMoveToSuperview() {
      super.didMoveToSuperview()
      moved()
    }

    /// Watches its new ancestors, and reports where it landed: never inside
    /// SwiftUI's update, on the main actor's next turn.
    private func moved() {
      visibility.observe(self)
      Task { @MainActor [weak self] in self?.report() }
    }

    private func report() {
      let drawn = ViewVisibilityObserver.isShown(self) && !traitCollection.isScreenCovered
      guard drawn != isDrawn else { return }
      isDrawn = drawn
      onChange?(drawn)
    }
  }
}

/// Running time as a clock (`0:42`, `12:03`, `1:02:03`), ticking each second.
struct ShellElapsedTime: View {
  let since: Date
  var until: Date? = nil
  /// Hidden or moving: shows the time once instead of ticking.
  var isPaused = false

  var body: some View {
    if let until {
      label(at: until)
    } else if isPaused {
      label(at: .now)
    } else {
      TimelineView(.periodic(from: since, by: 1)) { context in
        label(at: context.date)
      }
    }
  }

  private func label(at date: Date) -> some View {
    let seconds = max(0, Int(date.timeIntervalSince(since)))
    let duration = Duration.seconds(seconds)
    return Text(duration.formatted(.time(pattern: seconds >= 3_600 ? .hourMinuteSecond : .minuteSecond)))
      .accessibilityLabel(duration.formatted(.units(allowed: [.hours, .minutes, .seconds], width: .wide)))
  }
}
