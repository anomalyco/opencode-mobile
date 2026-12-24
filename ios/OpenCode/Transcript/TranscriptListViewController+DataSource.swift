import Observation
import SwiftUI
import UIKit

/// Shared visibility gate for hosted transcript cells (`UIHostingConfiguration`),
/// where `@Environment(\.scenePhase)` does not track covering screens or scene state.
/// Only active cell timelines (`InlineRowPulse`, `AgentActivityGlyph`, `WorkingLineRow`)
/// and text with a fade under way (`ArrivingText`) read `isPaused`, so settled text and
/// code cells never observe it. The list's own motion follows it (`landOffscreenMotion`).
@MainActor
@Observable
final class TranscriptTimelineGate {
  nonisolated deinit {}
  var isPaused = false

  /// Paused whenever the reader can't see the list: its controller off screen
  /// (`viewDidDisappear`), its scene in the background, another screen over it
  /// (`ScreenCoveredTrait`), or UIKit not drawing it (a hidden or transparent
  /// ancestor, no window).
  nonisolated static func pauses(listHidden: Bool, sceneInBackground: Bool, covered: Bool, drawn: Bool) -> Bool {
    listHidden || sceneInBackground || covered || !drawn
  }
}

extension EnvironmentValues {
  @Entry var transcriptTimelineGate: TranscriptTimelineGate? = nil
}

extension TranscriptListViewController {
  nonisolated enum Section: Hashable { case transcript }
  nonisolated enum ItemID: Hashable {
    case history
    case empty
    case message(String)
    case working
    case newDivider
  }

  /// One flattened row of an expanded Used N group. Each row is its own
  /// virtualized collection-view item; opening the row only changes this
  /// item's cell, never its siblings or the group header.
  nonisolated struct TranscriptToolGroupRow: Equatable, Sendable {
    var row: InlineToolRow
    /// The group entry that owns this row. Toggling/removing a group uses
    /// this explicit parent rather than guessing from row-id prefixes.
    var groupStableID: String
    var isFirst: Bool
    var isLast: Bool
  }

  nonisolated enum MessageRow: Equatable, Sendable {
    /// A user message carries its send failure and delivery note, so
    /// failing, retrying, and delivering reconfigure the row.
    case entry(TranscriptEntry, failure: TranscriptSendFailure? = nil, note: String? = nil)
    case queued(OpenCodeQueuedInput, note: String? = nil)
    /// A row of an open Used N group, flattened into the list.
    case toolRow(TranscriptToolGroupRow)
  }

  /// Stable diffable identity of a flattened Used N row, derived from its
  /// group's identity and the row's tool-derived id so it survives live
  /// updates, history prepends and scrolling.
  static func toolRowStableID(group: String, row: String) -> String {
    "\(group)#tool-row-\(row)"
  }

  nonisolated struct FlattenedToolRow: Equatable, Sendable {
    var stableID: String
    var row: TranscriptToolGroupRow
    var props: RowProps?
  }

  /// One open group's flattened rows, with collision-safe diffable ids and
  /// the subagent values a row's card needs. Shared by the toggle path and
  /// every later snapshot rebuild. `occupiedIDs` is every id already in the
  /// snapshot (top-level entries, queued rows and other open groups' rows);
  /// chosen ids are added to it so no two items ever collide.
  static func flattenedToolRows(
    _ tools: [OpenCodeTranscriptItem],
    groupStableID: String,
    subagents: [String: TranscriptSubagent],
    occupiedIDs: inout Set<String>
  ) -> [FlattenedToolRow] {
    let rows = InlineToolRow.rows(tools)
    let baseIDs = rows.map { toolRowStableID(group: groupStableID, row: $0.id) }
    let reservedBaseIDs = Set(baseIDs)
    return rows.enumerated().map { index, row in
      let baseID = baseIDs[index]
      let stableID: String
      if !occupiedIDs.contains(baseID) {
        stableID = baseID
      } else {
        var suffix = 1
        while true {
          let candidate = "\(baseID)#duplicate-\(suffix)"
          if !reservedBaseIDs.contains(candidate), !occupiedIDs.contains(candidate) {
            stableID = candidate
            break
          }
          suffix += 1
        }
      }
      occupiedIDs.insert(stableID)
      var props: RowProps?
      if case let .tool(call) = row.kind,
         call.name == "subagent" || call.name == "task",
         let sessionID = call.metadata["sessionID"]?.string,
         let subagent = subagents[sessionID] {
        var value = RowProps()
        value.subagents = [sessionID: subagent]
        props = value
      }
      return FlattenedToolRow(
        stableID: stableID,
        row: TranscriptToolGroupRow(
          row: row,
          groupStableID: groupStableID,
          isFirst: index == 0,
          isLast: index == rows.count - 1
        ),
        props: props
      )
    }
  }

  nonisolated struct RowProps: Equatable, Sendable {
    var canSendNow = false
    var canEditMessage = false
    /// The running reply's last text row: streamed text there holds its
    /// lines (`ArrivingText.holdsLines`); the run ending reconfigures it.
    var isGrowing = false
    var runErrorActions: [OpenCodeRunError.Action] = []
    var subagents: [String: TranscriptSubagent] = [:]
    /// The targets of the session IDs this row reported showing: an answer
    /// arriving reconfigures only the rows that show it.
    var sessionLinks: [String: SessionLinkTarget] = [:]
  }


  func collectionView(
    _ collectionView: UICollectionView,
    willDisplay cell: UICollectionViewCell,
    forItemAt indexPath: IndexPath
  ) {
    let item = dataSource.itemIdentifier(for: indexPath)
    if let row = (cell as? TranscriptHostingCell)?.emptyRow {
      isSceneInBackground = readSceneInBackground()
      configureEmptyCell(cell, row: row, pulsePaused: emptyPulsePaused)
    }
    if let item, let inserted = visit.pendingEntrances.removeValue(forKey: item),
       CACurrentMediaTime() - inserted.time < RowEntrance.window {
      RowEntrance.add(to: cell, style: inserted.style)
    }
    if !isApplyingSnapshot, !isExecutingCommands, !isInLayoutSubviews, case .message? = item, establishContentLayoutIfNeeded() {
      reportLayoutChanged()
    }
  }

  /// A row's height is known only while it is on screen: one that changed
  /// out of sight (while browsing) takes its height when it comes back.
  func collectionView(
    _ collectionView: UICollectionView,
    didEndDisplaying cell: UICollectionViewCell,
    forItemAt indexPath: IndexPath
  ) {
    releaseDemotedCell(cell)
    // The departing cell's own row: the snapshot may already have dropped `.empty`.
    if let row = (cell as? TranscriptHostingCell)?.emptyRow { configureEmptyCell(cell, row: row, pulsePaused: true) }
    // A reload ends one cell's display while its row stays on screen.
    guard let item = dataSource.itemIdentifier(for: indexPath), visit.growths[item] == nil,
          layoutFrame(at: indexPath)?.intersects(collectionView.bounds) != true
    else { return }
    visit.settledHeights[item] = nil
  }

  /// The loading pulse and hosted timelines stop in a background scene, behind
  /// another screen and off screen.
  var emptyPulsePaused: Bool {
    TranscriptTimelineGate.pauses(
      listHidden: isListHidden,
      sceneInBackground: isSceneInBackground,
      covered: traitCollection.isScreenCovered,
      drawn: isViewLoaded && ViewVisibilityObserver.isShown(collectionView)
    )
  }

  /// Watches the list's current ancestors, and catches up on what changed while it moved.
  func observeListVisibility() {
    guard isViewLoaded else { return }
    listVisibility.observe(collectionView)
    updateEmptyPulse()
  }

  var currentEmptyRow: TranscriptEmptyRow {
    TranscriptEmptyRow(
      isLoading: configuration.isLoading,
      showsEmptyState: configuration.showsEmptyState,
      loadingSince: visit.emptyLoadingSince
    )
  }

  func configureEmptyCell(_ cell: UICollectionViewCell, row: TranscriptEmptyRow, pulsePaused: Bool) {
    (cell as? TranscriptHostingCell)?.emptyRow = row
    cell.contentConfiguration = hosted(tuning: layoutTuning) {
      TranscriptEmptyView(
        isLoading: row.isLoading,
        showsEmptyState: row.showsEmptyState,
        loadingSince: row.loadingSince,
        pulsePaused: pulsePaused
      )
    }
  }

  /// Notifications can miss a list detached while backgrounded, so appearance re-reads it.
  func readSceneInBackground() -> Bool {
    if let scene = view.window?.windowScene { return scene.activationState == .background }
    return UIApplication.shared.applicationState == .background
  }

  func updateEmptyPulse() {
    let paused = emptyPulsePaused
    if timelineGate.isPaused != paused {
      timelineGate.isPaused = paused
    }
    guard isViewLoaded else { return }
    for cell in collectionView.visibleCells {
      guard let row = (cell as? TranscriptHostingCell)?.emptyRow else { continue }
      configureEmptyCell(cell, row: row, pulsePaused: paused)
    }
  }

  /// An ancestor's visibility or the cover trait changed: an ancestor's alpha
  /// can be set every frame of a drag, so only a flip reconfigures anything.
  /// Covered, the list's motion lands (`landOffscreenMotion`); uncovered, a
  /// New mark that arrived meanwhile is decided.
  func listVisibilityChanged() {
    // A page over the list (a pushed subagent hides it) ends a drag a
    // control lent it: its end goes to the page on top.
    if borrowedDrag.isActive, emptyPulsePaused {
      cancelBorrowedDrag()
      if !collectionView.isTracking { visit.isUserGestureActive = false }
    }
    guard timelineGate.isPaused != emptyPulsePaused else { return }
    updateEmptyPulse()
    if timelineGate.isPaused {
      cancelBorrowedDrag()
      if !collectionView.isTracking { visit.isUserGestureActive = false }
      forgetScrollToTop(reason: "covered")
      disarmTouchedSelection()
      clearReplySelection()
      markHandoff?.cancel()
      TouchProbe.transcriptPageChanged(reason: "covered")
      landOffscreenMotion()
    } else {
      releaseStrandedGesture(reason: "uncovered")
      TouchProbe.transcriptPageChanged(reason: "uncovered")
      // A New mark that landed while covered is decided on the screen it's read on.
      landOnNewMessagesIfBack()
    }
  }

  @objc func sceneEnteredBackground(_ note: Notification) {
    guard note.object as? UIScene === view.window?.windowScene else { return }
    isSceneInBackground = true
    inlineAudioPlayer.pause()
    markHandoff?.cancel()
    releaseKeyboardPlace(expectingKeyboardReturn: false, animated: false)
    cancelBorrowedDrag()
    if !collectionView.isTracking { visit.isUserGestureActive = false }
    updateEmptyPulse()
    landOffscreenMotion()
  }

  @objc func sceneWillEnterForeground(_ note: Notification) {
    guard note.object as? UIScene === view.window?.windowScene else { return }
    isSceneInBackground = false
    // Also covers a background notification missed while the list was detached.
    markHandoff?.cancel()
    // A drag held as the app left (kept above while its finger was down)
    // never reported its end.
    releaseStrandedGesture(reason: "foreground")
    updateEmptyPulse()
    // Before the scene's first frame back: the reader arrives on the decision.
    landOnNewMessagesIfBack(inFront: true)
  }

  @objc func sceneDidActivate(_ note: Notification) {
    guard note.object as? UIScene === view.window?.windowScene else { return }
    landOnNewMessagesIfBack()
  }

  func hosted(tuning: TranscriptLayoutTuning, @ViewBuilder _ row: () -> some View) -> UIContentConfiguration {
    UIHostingConfiguration { hostedRow(tuning: tuning, row) }.margins(.all, 0)
  }

  /// A row as its cell hosts it.
  func hostedRow(tuning: TranscriptLayoutTuning, @ViewBuilder _ row: () -> some View) -> some View {
    let gutter = tuning.contentGutter
#if DEBUG
    // Hosted cells don't inherit the app's SwiftUI environment, so the
    // lab's forced Reduce Motion (`-lab-reduce-motion`) reaches them here.
    let labReducesMotion = OpenCodeLab.reducesMotion
    return row()
      .padding(.horizontal, gutter)
      .readableColumn()
      .environment(\.transcriptLayoutTuning, tuning)
      .environment(\.transcriptTimelineGate, timelineGate)
      .environment(\.transcriptSelectionArming, selectionArming)
      .transformEnvironment(\._accessibilityReduceMotion) { if labReducesMotion { $0 = true } }
#else
    return row()
      .padding(.horizontal, gutter)
      .readableColumn()
      .environment(\.transcriptLayoutTuning, tuning)
      .environment(\.transcriptTimelineGate, timelineGate)
      .environment(\.transcriptSelectionArming, selectionArming)
#endif
  }

  func configureDataSource() {

    let messageRegistration = UICollectionView.CellRegistration<TranscriptHostingCell, String> { [weak self] cell, _, stableID in
      guard let self else { return }
      prepareCell(cell, for: .message(stableID))
#if DEBUG
      configurationsForTesting[stableID, default: 0] += 1
#endif
      guard let row = visit.messageRowsByStableID[stableID] else { return }
      // One root view for both kinds of row, so a pending message and the
      // delivered message it promotes into keep their SwiftUI identity.
      let props = visit.rowPropsByStableID[stableID] ?? RowProps()
      if case let .toolRow(toolRow) = row {
        cell.layoutProbe.rowKind = "tool-row"
        cell.contentConfiguration = hosted(tuning: layoutTuning) {
          TranscriptToolGroupRowView(
            row: toolRow.row,
            entryID: stableID,
            isFirst: toolRow.isFirst,
            isLast: toolRow.isLast,
            server: configuration.server,
            sessionID: configuration.sessionID,
            directory: configuration.directory,
            subagents: props.subagents,
            onOpenFile: { [weak self] in self?.onOpenFile($0) },
            disclosure: disclosure,
            send: { [weak self] in self?.send($0) }
          )
        }
        return
      }
      let entry: TranscriptEntry?
      let queued: OpenCodeQueuedInput?
      let failure: TranscriptSendFailure?
      let note: String?
      switch row {
      case let .entry(value, sendFailure, deliveryNote):
        (entry, queued, failure, note) = (value, nil, sendFailure, deliveryNote)
        cell.layoutProbe.rowKind = value.layoutKind
      case let .queued(value, deliveryNote):
        (entry, queued, failure, note) = (nil, value, nil, deliveryNote)
        cell.layoutProbe.rowKind = "pending"
      case .toolRow:
        return
      }
      let rowGrowth = imageGrowth(for: stableID)
      let canEditMessage = !configuration.isRunning && configuration.sessionID != nil
      cell.contentConfiguration = hosted(tuning: layoutTuning) {
        TranscriptMessageRow(
          rowID: stableID,
          entry: entry,
          queued: queued,
          failure: failure,
          deliveryNote: note,
          canSendNow: props.canSendNow,
          canEditMessage: canEditMessage,
          server: configuration.server,
          sessionID: configuration.sessionID,
          directory: configuration.directory,
          runErrorActions: props.runErrorActions,
          subagents: props.subagents,
          isGrowing: props.isGrowing,
          onPreviewImage: onPreviewImage,
          onOpenFile: { [weak self] in self?.onOpenFile($0) },
          disclosure: disclosure,
          revealArrival: (entry?.userMessageID ?? queued?.id).flatMap(agentReveal.arrival(of:)),
          run: visit.userRunsByStableID[stableID] ?? .alone,
          send: { [weak self] in self?.send($0) }
        )
        .environment(\.transcriptTextReveal, textReveal)
        .environment(\.imagePreviews, true)
        .environment(\.agentImageRowGrowth, rowGrowth)
        .environment(\.linkPreviewStore, linkPreviews)
        .environment(\.inlineAudioPlayer, inlineAudioPlayer)
        .environment(\.linkPreviewRevision, linkPreviews.revision(of: stableID))
        .environment(\.linkPreviewRow, stableID)
        .environment(\.sessionLinks, SessionLinkContext(targets: configuration.sessionLinks, row: stableID) { [weak self] ids in
          self?.sessionLinksAppeared(ids, row: stableID)
        })
        .environment(\.promotionMorph, visit.morphingItems.contains(.message(stableID)))
      }
    }

    let historyRegistration = UICollectionView.CellRegistration<TranscriptHostingCell, Void> { [weak self] cell, _, _ in
      guard let self else { return }
      prepareCell(cell, for: .history)
      cell.contentConfiguration = hosted(tuning: layoutTuning) {
        TranscriptHistoryStatusView(
          isLoading: configuration.isLoadingEarlier,
          error: configuration.earlierHistoryError,
          retry: { [weak self] in self?.send(.showEarlierTapped) }
        )
      }
    }

    let emptyRegistration = UICollectionView.CellRegistration<TranscriptHostingCell, Void> { [weak self] cell, _, _ in
      guard let self else { return }
      prepareCell(cell, for: .empty)
      configureEmptyCell(cell, row: currentEmptyRow, pulsePaused: emptyPulsePaused)
    }

    let newDividerRegistration = UICollectionView.CellRegistration<TranscriptHostingCell, Void> { [weak self] cell, _, _ in
      guard let self else { return }
      prepareCell(cell, for: .newDivider)
      cell.layoutProbe.rowKind = "new"
      cell.contentView.alpha = dividerMotion?.shownAlpha ?? 1
      configureDivider(cell)
    }

    let workingRegistration = UICollectionView.CellRegistration<TranscriptHostingCell, Void> { [weak self] cell, _, _ in
      guard let self else { return }
      prepareCell(cell, for: .working)
      LabMarks.mark("session_working_visible", sessionID: configuration.sessionID)
      cell.contentConfiguration = hosted(tuning: layoutTuning) {
        // Pinned to the top like message rows, so it grows in clipped.
        TopAnchoredRow {
          let activity = configuration.working ?? WorkingActivity(needsInput: configuration.hasPendingRequests)
          WorkingLineRow(activity: activity)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        // Cells don't inherit the session's environment. The run's key
        // names the orb, so it keeps its pose across reuse, remounts, and
        // a draft becoming its session.
        .environment(\.agentActivityScope, "\(configuration.server.persistenceID)|transcript")
      }
    }

    // Separate registrations per row family so UIKit never reconfigures a
    // message cell's hosting view into a status row (or vice versa), even when
    // HotReloadKit enables opaque return type erasure (`DebugReplaceableView`).
    dataSource = UICollectionViewDiffableDataSource<Section, ItemID>(collectionView: collectionView) {
      collectionView, indexPath, itemID in
      switch itemID {
      case let .message(stableID):
        collectionView.dequeueConfiguredReusableCell(using: messageRegistration, for: indexPath, item: stableID)
      case .history:
        collectionView.dequeueConfiguredReusableCell(using: historyRegistration, for: indexPath, item: ())
      case .empty:
        collectionView.dequeueConfiguredReusableCell(using: emptyRegistration, for: indexPath, item: ())
      case .newDivider:
        collectionView.dequeueConfiguredReusableCell(using: newDividerRegistration, for: indexPath, item: ())
      case .working:
        collectionView.dequeueConfiguredReusableCell(using: workingRegistration, for: indexPath, item: ())
      }
    }
  }

  private func prepareCell(_ cell: TranscriptHostingCell, for itemID: ItemID) {
    // Configured anew (a dequeue or a reconfigure): its content may differ.
    cell.invalidateMeasurement()
    cell.emptyRow = nil
    cell.layoutProbe.sessionID = configuration.sessionID
    cell.layoutProbe.rowKind = "status"
    cell.backgroundConfiguration = UIBackgroundConfiguration.clear()
    // A send flight hides its bubble's content; a reused cell shows its own.
    cell.contentView.alpha = 1
    // Nor does it keep another row's morph: a morph running on this cell
    // for another row (scrolled off and reused) lands first.
    // A growing row's edge on the promotion's spring stays with its row
    // through a reconfigure.
    let ownEdge = (cell.mask as? SpringEdgeView)?.item == itemID
    if let other = activeMorphs.first(where: { $0.value.cell === cell }) {
      if other.key != itemID {
        finishMorphs([other.key])
        Self.shedMorph(from: cell)
      }
    } else {
      // This row's morph on another cell (dequeued anew) lands there.
      if let mine = activeMorphs[itemID], mine.cell !== cell { finishMorphs([itemID]) }
      Self.shedMorph(from: cell, keepingEdge: ownEdge)
    }
    // A disclosure's edge belongs to the row it moves, not a reuse of its cell.
    if let index = maskedCells.firstIndex(where: { $0.cell === cell }) {
      if maskedCells[index].item != itemID {
        cell.mask = nil
        maskedCells.remove(at: index)
      }
    } else if !ownEdge {
      cell.mask = nil
    }
    if visit.growths[itemID] != nil, let edge = visit.growthEdges[itemID] { cell.adoptGrowthEdge(edge) }
    switch itemID {
    case .message, .working:
      cell.fittedHeight = { [weak self] measured, frame in
        self?.fittedHeight(for: itemID, measured: measured, frame: frame) ?? measured
      }
    case .empty:
      cell.fittedHeight = { [weak self] measured, _ in
        self?.fittedEmptyHeight(measured: measured) ?? measured
      }
      cell.clipsToBounds = false
    case .newDivider:
      cell.fittedHeight = { [weak self] measured, _ in
        self?.fittedDividerHeight(measured: measured) ?? measured
      }
      cell.clipsToBounds = false
    case .history:
      cell.fittedHeight = nil
      cell.clipsToBounds = false
    }
  }


  /// Stable ids are the collection view's item identifiers, so a collision
  /// here would trap in the diffable data source (TestFlight build 81 died
  /// this way on duplicate row identity). A stable id is a function of the
  /// entry id, so this also covers duplicate entries. Entries win over
  /// queued rows and the first occurrence wins; the assertion keeps the bug
  /// visible in development without taking the app down for a tester.
  func buildSnapshotItems(
    from configuration: Configuration,
    supersededQueuedIDs: Set<String>
  ) -> (items: [ItemID], queuedItems: [ItemID]) {
    let entryStableIDs = configuration.entries.map { visit.entryStableIDs[$0.id] ?? $0.id }
    let queuedStableIDs = configuration.queuedInputs.map { visit.queuedStableIDs[$0.id] ?? $0.id }
    // Reserve every top-level identity before flattening any group, so a
    // flattened row can never take another entry's or queue row's id.
    var occupiedIDs = Set(entryStableIDs)
    occupiedIDs.formUnion(queuedStableIDs)
    var entryRows: [(String, MessageRow)] = []
    entryRows.reserveCapacity(configuration.entries.count)
    var flattenedProps: [String: RowProps] = [:]
    for (index, entry) in configuration.entries.enumerated() {
      let stableID = entryStableIDs[index]
      entryRows.append((stableID, .entry(
        entry,
        failure: entry.userMessageID.flatMap { configuration.failedSends[$0] },
        note: entry.userMessageID.flatMap { configuration.deliveryNotes[$0] }
      )))
      // An open Used N group flattens its rows into first-class items in
      // this same snapshot: every row is live (no pages, no hidden rows),
      // and the collection view only hosts the handful in its viewport.
      guard case let .toolGroup(_, tools) = entry,
            disclosure.isToolGroupExpanded(stableID) else { continue }
      let flattenedRows = Self.flattenedToolRows(
        tools, groupStableID: stableID, subagents: configuration.subagents, occupiedIDs: &occupiedIDs
      )
      for flattened in flattenedRows {
        entryRows.append((flattened.stableID, .toolRow(flattened.row)))
        if let props = flattened.props { flattenedProps[flattened.stableID] = props }
      }
    }
    let queuedRows = configuration.queuedInputs
      .filter {
        ($0.isCompaction || !$0.text.isEmpty || !$0.images.isEmpty || !$0.files.isEmpty) && !supersededQueuedIDs.contains($0.id)
      }
      .map { input in
        (visit.queuedStableIDs[input.id] ?? input.id, MessageRow.queued(input, note: configuration.deliveryNotes[input.id]))
      }
    var rowsByStableID: [String: MessageRow] = [:]
    var propsByStableID: [String: RowProps] = [:]
    let growingStableID: String? = configuration.isRunning
      ? entryRows.last { row in
        if case .entry(.single(.assistantMarkdown), _, _) = row.1 { true } else { false }
      }?.0
      : nil
    func admit(_ rows: [(String, MessageRow)]) -> [ItemID] {
      rows.compactMap { stableID, row in
        guard rowsByStableID[stableID] == nil else { return nil }
        rowsByStableID[stableID] = row
        switch row {
        case let .entry(entry, failure, note):
          var props = RowProps()
          props.isGrowing = stableID == growingStableID
          if !configuration.isRunning, configuration.sessionID != nil,
             failure == nil, note == nil,
             TranscriptUserMessage.isEditableUserEntry(entry) {
            props.canEditMessage = true
          }
          if case let .single(.runError(id, _)) = entry, configuration.actionableRunErrorID == id {
            props.runErrorActions = configuration.actionableRunErrorActions
          }
          if !configuration.subagents.isEmpty {
            let subagentIDs = entry.subagentSessionIDs
            if !subagentIDs.isEmpty {
              props.subagents = Dictionary(
                subagentIDs.compactMap { id in configuration.subagents[id].map { (id, $0) } },
                uniquingKeysWith: { _, new in new }
              )
            }
          }
          if !configuration.sessionLinks.isEmpty, let ids = visit.sessionLinkIDsByStableID[stableID] {
            props.sessionLinks = Dictionary(
              ids.compactMap { id in configuration.sessionLinks[id].map { (id, $0) } },
              uniquingKeysWith: { _, new in new }
            )
          }
          if props != RowProps() { propsByStableID[stableID] = props }
        case let .queued(input, _):
          if !configuration.isRunning, input.delivery == .steer, !input.isCompaction, input.notice == nil {
            propsByStableID[stableID] = RowProps(canSendNow: true)
          }
        case .toolRow:
          if let props = flattenedProps[stableID] { propsByStableID[stableID] = props }
        }
        return .message(stableID)
      }
    }
    let entryItems = admit(entryRows)
    let queuedItems = admit(queuedRows)
    if entryItems.count + queuedItems.count != entryRows.count + queuedRows.count {
      assertionFailure("Duplicate transcript row stable ids: \(Dictionary(grouping: entryRows.map(\.0) + queuedRows.map(\.0), by: { $0 }).filter { $0.value.count > 1 }.keys.sorted())")
    }
    visit.messageRowsByStableID = rowsByStableID
    visit.rowPropsByStableID = propsByStableID

    var items: [ItemID] = []
    // A draft's setup sits above the composer instead.
    let showsEmptyRow = configuration.entries.isEmpty
      && configuration.queuedInputs.isEmpty
      && !configuration.isRunning
      && configuration.earlierHistoryError == nil
      && !configuration.isDraft
      && (configuration.isLoading || configuration.showsEmptyState)
    if !showsEmptyRow, configuration.hasEarlierItems || configuration.isLoadingEarlier || configuration.earlierHistoryError != nil {
      items.append(.history)
    }
    if showsEmptyRow {
      items.append(.empty)
    }
    items.append(contentsOf: entryItems)
    // Above the first entry the reader hadn't seen, unless it all fit.
    if let mark = configuration.newMessages,
       Self.drawsNewMessagesDivider(mark, fitting: visit.fittingNewMessages, decision: visit.newMessagesDecision),
       let index = items.firstIndex(of: .message(visit.entryStableIDs[mark.entryID] ?? mark.entryID)) {
      items.insert(.newDivider, at: index)
    }
    // Working closes the transcript; steering messages wait below it until
    // the agent takes them. Accepted, one moves up past Working into its
    // place (`promotesPastWorking`), so Working stays last.
    if configuration.isRunning { items.append(.working) }
    items.append(contentsOf: queuedItems)
    visit.userRunsByStableID = Self.userRuns(in: items, rows: rowsByStableID)
    return (items, queuedItems)
  }

  /// Runs of adjacent user messages: delivered ones, and steering ones
  /// waiting under Working, each read as one block (`UserMessageRun`).
  private static func userRuns(in items: [ItemID], rows: [String: MessageRow]) -> [String: UserMessageRun] {
    let members = items.map { item -> UserMessageRun.Member? in
      guard case let .message(stableID) = item, let row = rows[stableID] else { return nil }
      return runMember(row)
    }
    var runs: [String: UserMessageRun] = [:]
    for (item, run) in zip(items, UserMessageRun.plan(members)) {
      guard case let .message(stableID) = item, let run else { continue }
      runs[stableID] = run
    }
    return runs
  }

  /// A plain user message, delivered or steering; a line under it (a failed
  /// send, a delivery note, a call log caption) ends its run.
  private static func runMember(_ row: MessageRow) -> UserMessageRun.Member? {
    func carriesCallLog(_ names: [String]) -> Bool { names.contains { $0.hasPrefix("voice-call-") } }
    // Read off the row's parts, never by parsing its text: this runs for
    // every user row on every update.
    func shape(_ member: inout UserMessageRun.Member, text: String, hasAttachments: Bool) {
      // A shared location is a card above the bubble (`SharedLocation.parse`
      // rejects on its prefix, so this stays cheap).
      let location = SharedLocation.parse(text)
      let hasText = location.map { !$0.remainder.isEmpty } ?? !text.isEmpty
      member.endsWithBubble = hasText
      member.startsWithBubble = hasText && !hasAttachments && location == nil
    }
    switch row {
    case let .entry(entry, failure, note):
      // `TranscriptUserMessage(entry:)`'s test, without parsing the text on every update.
      guard case let .userGroup(_, items, _) = entry, let id = entry.userMessageID,
            items.allSatisfy({ TranscriptEntry.promptID(for: $0) == id }) else { return nil }
      let files = items.flatMap { item -> [String] in
        if case let .userFiles(_, files) = item { return files.map(\.name) }
        return []
      }
      var member = UserMessageRun.Member(pending: false, endsRun: failure != nil || note != nil || carriesCallLog(files))
      let text = items.lazy.compactMap { item -> String? in
        if case let .userText(_, text, _) = item { return text }
        return nil
      }.first ?? ""
      let hasAttachments = items.contains { item in
        switch item {
        case let .userImages(_, images): !images.isEmpty
        case let .userFiles(_, files): !files.isEmpty
        default: false
        }
      }
      shape(&member, text: text, hasAttachments: hasAttachments)
      return member
    case let .queued(input, note):
      guard input.delivery == .steer, !input.isCompaction, input.notice == nil else { return nil }
      var member = UserMessageRun.Member(pending: true, endsRun: note != nil || carriesCallLog(input.files.map(\.name)))
      shape(&member, text: input.text, hasAttachments: !input.images.isEmpty || !input.files.isEmpty || !input.input.inlineFiles.isEmpty)
      return member
    case .toolRow:
      return nil
    }
  }

  func lastKeptEntryIndex(in items: [ItemID], oldItems: Set<ItemID>) -> Int? {
    items.lastIndex { item in
      guard oldItems.contains(item), case let .message(stableID) = item,
            case .entry? = visit.messageRowsByStableID[stableID] else { return false }
      return true
    }
  }

  func rowKind(of item: ItemID, in rows: [String: MessageRow]) -> String {
    guard case let .message(id) = item else { return Self.traceID(item) }
    return switch rows[id] {
    case let .entry(entry, _, _)?: entry.layoutKind
    case .queued?: "pending"
    case .toolRow?: "tool-row"
    case nil: "row"
    }
  }


  /// A delivered transcript row a browsing reader can anchor to (an entry
  /// or one flattened row of an open Used N group).
  static func isReadingRow(_ row: MessageRow?) -> Bool {
    switch row {
    case .entry?, .toolRow?: true
    default: false
    }
  }

  static func isReplyEndRow(_ row: MessageRow?) -> Bool {
    if case let .entry(entry, _, _)? = row, case .replyEnd = entry { return true }
    return false
  }

  static func sameKind(_ old: MessageRow?, _ new: MessageRow?) -> Bool {
    switch (old, new) {
    case (.entry?, .entry?), (.queued?, .queued?), (.toolRow?, .toolRow?): true
    default: false
    }
  }

  static func userMessage(in row: MessageRow) -> TranscriptUserMessage? {
    switch row {
    case let .entry(entry, _, _): TranscriptUserMessage(entry: entry)
    case let .queued(input, _): TranscriptUserMessage(queued: input)
    case .toolRow: nil
    }
  }
}

extension TranscriptListViewController {
  /// A row showing session IDs: remembered so their answers reconfigure it,
  /// and asked about once per screen, unless a lookup failed and the screen
  /// forgot the ID (`forgetSessionLinks`): then it asks again.
  func sessionLinksAppeared(_ ids: [String], row stableID: String) {
    let known = visit.sessionLinkIDsByStableID[stableID, default: []]
    guard !ids.allSatisfy({ known.contains($0) && configuration.sessionLinks[$0] != nil }) else { return }
    visit.sessionLinkIDsByStableID[stableID] = known.union(ids)
    send(.sessionLinksAppeared(ids))
  }
}
