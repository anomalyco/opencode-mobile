import ComposableArchitecture
import Foundation
import Sharing
import Testing
import UIKit
@testable import OpenCode

@MainActor
@Suite(.serialized)
struct DrawerPinDragStatusTests {
  private let server = OpenCodeServer(url: "http://localhost:9411", username: "", password: "")
  private let now = Date(timeIntervalSince1970: 1_800_000_000)

  private func makeSession(
    _ id: String,
    age: TimeInterval,
    unread: Bool = false,
    busyMs: Int64? = nil
  ) -> OpenCodeSession {
    let updated = now.addingTimeInterval(-age)
    let updatedMs = Int64(updated.timeIntervalSince1970 * 1_000)
    return OpenCodeSession(
      id: id,
      title: "Title \(id)",
      projectID: "p",
      directory: "/work/p",
      updatedAt: updated,
      idleMilliseconds: busyMs == nil ? updatedMs : nil,
      viewedMilliseconds: unread ? updatedMs - 5_000 : updatedMs,
      busyMilliseconds: busyMs
    )
  }

  private func makeInputs(serverCount: Int = 1) -> DrawerListInputs {
    DrawerListInputs(
      selectedSessionID: nil,
      reducedMotion: false,
      increasedContrast: false,
      isDrawerVisible: true,
      customBottom: false,
      hardBottomEdge: false,
      topGap: 0,
      bottomGap: 0,
      style: DrawerListStyle(),
      serverCount: serverCount
    )
  }

  private func makeState(
    sessions: [OpenCodeSession],
    active: Set<String> = [],
    attention: Set<String> = [],
    pinned: [String] = []
  ) -> HomeFeature.State {
    var state = HomeFeature.State(
      server: server,
      snapshot: .init(projects: [], sessions: sessions, activeSessionIDs: active)
    )
    state.hasConnected = true
    state.connectionStatus = .connected
    state.attentionSessionIDs = attention
    state.sidebarBox.preferences.withLock { $0 = SidebarPreferences() }
    state.sidebarBox.collapsedIDs.withLock { $0 = [:] }
    state.sidebarBox.sections.withLock { $0 = [] }
    state.sidebarBox.hiddenEntries.withLock { $0 = [:] }
    state.$hiddenSessionKeys.withLock { $0 = [] }
    state.$pinnedSessionKeys.withLock { $0 = pinned.map(state.sessionKey) }
    return state
  }

  private func resetShared(_ state: HomeFeature.State) {
    state.sidebarBox.preferences.withLock { $0 = SidebarPreferences() }
    state.sidebarBox.collapsedIDs.withLock { $0 = [:] }
    state.sidebarBox.sections.withLock { $0 = [] }
    state.sidebarBox.hiddenEntries.withLock { $0 = [:] }
    state.$hiddenSessionKeys.withLock { $0 = [] }
    state.$pinnedSessionKeys.withLock { $0 = [] }
  }

  private func mount(
    plan: DrawerPinDrag.LayoutPlan
  ) -> (window: UIWindow, collectionView: StatusPinTestCollectionView, rowViews: [String: DrawerRowInteraction.DrawerRowView]) {
    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
    let collectionView = StatusPinTestCollectionView(
      frame: window.bounds,
      collectionViewLayout: UICollectionViewFlowLayout()
    )
    window.addSubview(collectionView)
    var rowViews: [String: DrawerRowInteraction.DrawerRowView] = [:]
    for slot in plan.current {
      let minY = plan.currentOffsets[slot.key] ?? 0
      switch slot.key {
      case .pinnedHeader:
        collectionView.addHeaderCell(kind: .pinned, sectionID: SidebarSectionID.pinned, minY: minY, height: slot.height)
      case let .bodyHeader(id):
        collectionView.addHeaderCell(kind: .recents, sectionID: id, minY: minY, height: slot.height)
      case let .row(id):
        let (_, view) = collectionView.addRowCellWithView(sessionID: id, minY: minY, height: slot.height)
        rowViews[id] = view
      }
    }
    return (window, collectionView, rowViews)
  }

  @Test func supportsPinDragUnderStatusGrouping() {
    var state = makeState(sessions: [makeSession("a", age: 10)])
    defer { resetShared(state) }

    // Default grouping is `.status`.
    #expect(state.sidebarPreferences.effectiveGroupBy == .status)
    #expect(state.supportsPinDrag(serverCount: 1))

    // Collapsed `main` left over from `.none` mode does not affect `.status`.
    state.sidebarBox.collapsedIDs.withLock { $0[server.persistenceID] = [SidebarSectionID.main] }
    #expect(state.supportsPinDrag(serverCount: 1))

    // Collapsing pinned or any of the three status buckets disables drag while
    // not searching (even when the bucket is currently empty), and searching
    // re-enables it because search ignores collapse and flattens to `main`.
    for sectionID in [
      SidebarSectionID.pinned,
      SidebarSectionID.statusNeedsYou,
      SidebarSectionID.statusRunning,
      SidebarSectionID.statusIdle,
    ] {
      state.search = ""
      state.sidebarBox.collapsedIDs.withLock { $0[server.persistenceID] = [sectionID] }
      #expect(!state.supportsPinDrag(serverCount: 1), "Expected collapsed \(sectionID) to disable pin drag")

      state.search = "Title"
      #expect(state.supportsPinDrag(serverCount: 1), "Expected search to bypass collapsed \(sectionID)")
    }

    // In `.none` mode, collapsed `main` disables drag while collapsed status buckets do not.
    state.search = ""
    state.sidebarBox.preferences.withLock { $0.groupBy = .none }
    state.sidebarBox.collapsedIDs.withLock { $0[server.persistenceID] = [SidebarSectionID.statusNeedsYou] }
    #expect(state.supportsPinDrag(serverCount: 1))
    state.sidebarBox.collapsedIDs.withLock { $0[server.persistenceID] = [SidebarSectionID.main] }
    #expect(!state.supportsPinDrag(serverCount: 1))

    // Gated-off configurations.
    state.sidebarBox.collapsedIDs.withLock { $0 = [:] }
    state.sidebarBox.preferences.withLock { $0 = SidebarPreferences(groupBy: .project) }
    #expect(!state.supportsPinDrag(serverCount: 1))

    state.sidebarBox.preferences.withLock { $0 = SidebarPreferences(sort: .manual) }
    #expect(!state.supportsPinDrag(serverCount: 1))

    state.sidebarBox.preferences.withLock { $0 = SidebarPreferences(groupBy: .status, showProject: true) }
    #expect(!state.supportsPinDrag(serverCount: 1))

    state.sidebarBox.preferences.withLock { $0 = SidebarPreferences(groupBy: .status, showServer: true) }
    #expect(state.supportsPinDrag(serverCount: 1))
    #expect(!state.supportsPinDrag(serverCount: 2))

    state.sidebarBox.preferences.withLock { $0 = SidebarPreferences(groupBy: .status) }
    state.sidebarBox.sections.withLock {
      $0 = [SidebarSection(id: "other", name: "Other", sessionKeys: ["other-server|x"])]
    }
    #expect(state.supportsPinDrag(serverCount: 1))
    state.sidebarBox.sections.withLock {
      $0 = [SidebarSection(id: "mine", name: "Mine", sessionKeys: [state.sessionKey("a")])]
    }
    #expect(!state.supportsPinDrag(serverCount: 1))
  }

  @Test func pinningFromRunningShiftsPrecedingStatusBucketsAndLeavesFollowingPut() throws {
    let p = makeSession("p", age: 50)
    let u1 = makeSession("u1", age: 40, unread: true)
    let r1 = makeSession("r1", age: 30, busyMs: 1_000)
    let r2 = makeSession("r2", age: 20, busyMs: 2_000)
    let i1 = makeSession("i1", age: 10)
    let state = makeState(sessions: [p, u1, r1, r2, i1], active: ["r1", "r2"], pinned: ["p"])
    defer { resetShared(state) }

    let inputs = makeInputs()
    let model = DrawerListModel.build(state: state, inputs: inputs, liftedID: nil, catchUpMounted: false, whatsNewMounted: false)
    let pinDrag = DrawerPinDrag()
    let stride = pinDrag.rowStride
    let plan = DrawerListController.makePinDragLayoutPlan(
      sessionID: "r1",
      state: state,
      model: model,
      inputs: inputs,
      hasLeadingShortcuts: false,
      rowStride: stride,
      traits: UITraitCollection(),
      now: now
    )
    #expect(plan.removedBodyHeaders.isEmpty)
    #expect(plan.replacedHeader == nil)

    let (window, collectionView, rowViews) = mount(plan: plan)
    defer {
      pinDrag.resetAllCellsAndCleanup()
      _ = window
    }
    let source = try #require(rowViews["r1"])
    let startY = try #require(plan.currentOffsets[.row("r1")]) + stride / 2
    let dragSession = StatusPinTestDragSession(point: CGPoint(x: 160, y: startY))
    pinDrag.beginDrag(
      sessionID: "r1",
      isPinnedSection: false,
      pinnedIDs: ["p"],
      recentIDs: ["u1", "r1", "r2", "i1"],
      unpinnedRecentsIndex: 0,
      showsShortcuts: false,
      reducedMotion: false,
      dragSession: dragSession,
      sourceView: source,
      layout: plan,
      onZoneCrossed: { _ in },
      onSlotChanged: {},
      onDrop: { _, _ in },
      onSetLifted: { _ in }
    )

    let pinnedRowY = try #require(plan.currentOffsets[.row("p")]) + 4
    dragSession.point = CGPoint(x: 160, y: pinnedRowY)
    pinDrag.updateDrag(session: dragSession, near: source)
    #expect(pinDrag.hoverTarget == .pinned(0))

    #expect(abs(pinDrag.targetShift(for: .row("p"), in: collectionView) - stride) < 0.01)
    #expect(abs(pinDrag.targetShift(for: .bodyHeader(SidebarSectionID.statusNeedsYou), in: collectionView) - stride) < 0.01)
    #expect(abs(pinDrag.targetShift(for: .row("u1"), in: collectionView) - stride) < 0.01)
    #expect(abs(pinDrag.targetShift(for: .bodyHeader(SidebarSectionID.statusRunning), in: collectionView) - stride) < 0.01)
    #expect(abs(pinDrag.targetShift(for: .row("r2"), in: collectionView)) < 0.01)
    #expect(abs(pinDrag.targetShift(for: .bodyHeader(SidebarSectionID.statusIdle), in: collectionView)) < 0.01)
    #expect(abs(pinDrag.targetShift(for: .row("i1"), in: collectionView)) < 0.01)
  }

  @Test func pinningSoleUnreadRowRemovesHeaderAndShiftsFollowingUpByRowPlusHeader() throws {
    let p = makeSession("p", age: 30)
    let u1 = makeSession("u1", age: 20, unread: true)
    let i1 = makeSession("i1", age: 10)
    let state = makeState(sessions: [p, u1, i1], pinned: ["p"])
    defer { resetShared(state) }

    let inputs = makeInputs()
    let model = DrawerListModel.build(state: state, inputs: inputs, liftedID: nil, catchUpMounted: false, whatsNewMounted: false)
    let pinDrag = DrawerPinDrag()
    let stride = pinDrag.rowStride
    let plan = DrawerListController.makePinDragLayoutPlan(
      sessionID: "u1",
      state: state,
      model: model,
      inputs: inputs,
      hasLeadingShortcuts: false,
      rowStride: stride,
      traits: UITraitCollection(),
      now: now
    )

    let unreadHeader = DrawerPinDrag.ItemKey.bodyHeader(SidebarSectionID.statusNeedsYou)
    let idleHeader = DrawerPinDrag.ItemKey.bodyHeader(SidebarSectionID.statusIdle)
    #expect(plan.removedBodyHeaders == [unreadHeader])
    #expect(plan.replacedHeader == nil)
    #expect(plan.isRemovedNonReplacedBodyHeader(unreadHeader))

    let unreadHeaderH = try #require(plan.heights[unreadHeader])
    // Within the body (excluding the +stride growth of Pinned), Recent moves up by row + header.
    let idleBodyDelta = (try #require(plan.alternateOffsets[idleHeader]) - plan.alternateBodyStart)
      - (try #require(plan.currentOffsets[idleHeader]) - plan.currentBodyStart)
    #expect(abs(idleBodyDelta + (stride + unreadHeaderH)) < 0.01)

    let (window, collectionView, rowViews) = mount(plan: plan)
    defer {
      pinDrag.resetAllCellsAndCleanup()
      _ = window
    }
    let source = try #require(rowViews["u1"])
    let startY = try #require(plan.currentOffsets[.row("u1")]) + stride / 2
    let dragSession = StatusPinTestDragSession(point: CGPoint(x: 160, y: startY))
    pinDrag.beginDrag(
      sessionID: "u1",
      isPinnedSection: false,
      pinnedIDs: ["p"],
      recentIDs: ["u1", "i1"],
      unpinnedRecentsIndex: 0,
      showsShortcuts: false,
      reducedMotion: false,
      dragSession: dragSession,
      sourceView: source,
      layout: plan,
      onZoneCrossed: { _ in },
      onSlotChanged: {},
      onDrop: { _, _ in },
      onSetLifted: { _ in }
    )

    dragSession.point = CGPoint(x: 160, y: try #require(plan.currentOffsets[.row("p")]) + 4)
    pinDrag.updateDrag(session: dragSession, near: source)
    #expect(pinDrag.hoverTarget == .pinned(0))

    // Net shift = +stride (added to Pinned) - (stride + unreadHeaderH) (removed from body).
    let expectedNetShift = stride - (stride + unreadHeaderH)
    #expect(abs(pinDrag.targetShift(for: unreadHeader, in: collectionView) - stride) < 0.01)
    #expect(abs(pinDrag.targetShift(for: idleHeader, in: collectionView) - expectedNetShift) < 0.01)
    #expect(abs(pinDrag.targetShift(for: .row("i1"), in: collectionView) - expectedNetShift) < 0.01)
  }

  @Test func unpinningIntoAbsentUnreadBucketLandsBelowNewHeaderAndShiftsFollowingDown() throws {
    let p = makeSession("p", age: 30)
    let u1 = makeSession("u1", age: 20, unread: true)
    let i1 = makeSession("i1", age: 10)
    let state = makeState(sessions: [p, u1, i1], pinned: ["p", "u1"])
    defer { resetShared(state) }

    let inputs = makeInputs()
    let model = DrawerListModel.build(state: state, inputs: inputs, liftedID: nil, catchUpMounted: false, whatsNewMounted: false)
    let pinDrag = DrawerPinDrag()
    let stride = pinDrag.rowStride
    let plan = DrawerListController.makePinDragLayoutPlan(
      sessionID: "u1",
      state: state,
      model: model,
      inputs: inputs,
      hasLeadingShortcuts: false,
      rowStride: stride,
      traits: UITraitCollection(),
      now: now
    )

    let unreadHeader = DrawerPinDrag.ItemKey.bodyHeader(SidebarSectionID.statusNeedsYou)
    let idleHeader = DrawerPinDrag.ItemKey.bodyHeader(SidebarSectionID.statusIdle)
    #expect(plan.currentOffsets[unreadHeader] == nil)
    let unreadHeaderOffset = try #require(plan.alternateOffsets[unreadHeader])
    let unreadHeaderH = try #require(plan.heights[unreadHeader])
    let expectedLandingMinY = try #require(plan.alternateOffsets[.row("u1")])
    #expect(abs(expectedLandingMinY - (unreadHeaderOffset + unreadHeaderH)) < 0.01)

    // Within the body (excluding the -stride shrink of Pinned), Recent moves down by row + header.
    let idleBodyDelta = (try #require(plan.alternateOffsets[idleHeader]) - plan.alternateBodyStart)
      - (try #require(plan.currentOffsets[idleHeader]) - plan.currentBodyStart)
    #expect(abs(idleBodyDelta - (stride + unreadHeaderH)) < 0.01)

    let (window, collectionView, rowViews) = mount(plan: plan)
    defer {
      pinDrag.resetAllCellsAndCleanup()
      _ = window
    }
    let source = try #require(rowViews["u1"])
    let startY = try #require(plan.currentOffsets[.row("u1")]) + stride / 2
    let dragSession = StatusPinTestDragSession(point: CGPoint(x: 160, y: startY))
    pinDrag.beginDrag(
      sessionID: "u1",
      isPinnedSection: true,
      pinnedIDs: ["p", "u1"],
      recentIDs: ["i1"],
      unpinnedRecentsIndex: 0,
      showsShortcuts: false,
      reducedMotion: false,
      dragSession: dragSession,
      sourceView: source,
      layout: plan,
      onZoneCrossed: { _ in },
      onSlotChanged: {},
      onDrop: { _, _ in },
      onSetLifted: { _ in }
    )

    let dropY = try #require(plan.currentOffsets[.row("i1")]) + stride / 2
    dragSession.point = CGPoint(x: 160, y: dropY)
    pinDrag.updateDrag(session: dragSession, near: source)
    #expect(pinDrag.hoverTarget == .recent)

    let landing = try #require(pinDrag.landingTarget(near: source))
    #expect(abs(landing.center.y - (expectedLandingMinY + stride / 2)) < 0.5)
    let draggedSpringTarget = try #require(pinDrag.cellSprings[.row("u1")]?.target)
    #expect(abs(draggedSpringTarget - expectedLandingMinY) < 0.5)

    // Net shift = -stride (removed from Pinned) + (stride + unreadHeaderH) (added to body).
    let expectedNetShift = -stride + (stride + unreadHeaderH)
    #expect(abs(pinDrag.targetShift(for: idleHeader, in: collectionView) - expectedNetShift) < 0.01)
    #expect(abs(pinDrag.targetShift(for: .row("i1"), in: collectionView) - expectedNetShift) < 0.01)
  }

  @Test func pinningLastUnpinnedRowReplacesStatusHeaderWithMainWithoutExtraDrop() throws {
    let p = makeSession("p", age: 20)
    let i1 = makeSession("i1", age: 10)
    let state = makeState(sessions: [p, i1], pinned: ["p"])
    defer { resetShared(state) }

    let inputs = makeInputs()
    let model = DrawerListModel.build(state: state, inputs: inputs, liftedID: nil, catchUpMounted: false, whatsNewMounted: false)
    let pinDrag = DrawerPinDrag()
    let stride = pinDrag.rowStride
    let plan = DrawerListController.makePinDragLayoutPlan(
      sessionID: "i1",
      state: state,
      model: model,
      inputs: inputs,
      hasLeadingShortcuts: false,
      rowStride: stride,
      traits: UITraitCollection(),
      now: now
    )

    let idleHeader = DrawerPinDrag.ItemKey.bodyHeader(SidebarSectionID.statusIdle)
    let mainHeader = DrawerPinDrag.ItemKey.bodyHeader(SidebarSectionID.main)
    #expect(plan.replacedHeader?.from == idleHeader)
    #expect(plan.replacedHeader?.to == mainHeader)
    #expect(!plan.isRemovedNonReplacedBodyHeader(idleHeader))

    let (window, collectionView, rowViews) = mount(plan: plan)
    defer {
      pinDrag.resetAllCellsAndCleanup()
      _ = window
    }
    let source = try #require(rowViews["i1"])
    let startY = try #require(plan.currentOffsets[.row("i1")]) + stride / 2
    let dragSession = StatusPinTestDragSession(point: CGPoint(x: 160, y: startY))
    var swappedMainCell: UICollectionViewCell?
    pinDrag.beginDrag(
      sessionID: "i1",
      isPinnedSection: false,
      pinnedIDs: ["p"],
      recentIDs: ["i1"],
      unpinnedRecentsIndex: 0,
      showsShortcuts: false,
      reducedMotion: false,
      dragSession: dragSession,
      sourceView: source,
      layout: plan,
      onZoneCrossed: { _ in },
      onSlotChanged: {},
      onDrop: { _, _ in
        collectionView.clearCells()
        for slot in plan.alternate {
          let minY = plan.alternateOffsets[slot.key] ?? 0
          switch slot.key {
          case .pinnedHeader:
            collectionView.addHeaderCell(kind: .pinned, sectionID: SidebarSectionID.pinned, minY: minY, height: slot.height)
          case let .bodyHeader(id):
            let cell = collectionView.addHeaderCell(kind: .recents, sectionID: id, minY: minY, height: slot.height)
            if id == SidebarSectionID.main { swappedMainCell = cell }
          case let .row(id):
            _ = collectionView.addRowCellWithView(sessionID: id, minY: minY, height: slot.height)
          }
        }
      },
      onSetLifted: { _ in }
    )

    dragSession.point = CGPoint(x: 160, y: try #require(plan.currentOffsets[.row("p")]) + stride + 2)
    pinDrag.updateDrag(session: dragSession, near: source)
    #expect(pinDrag.hoverTarget == .pinned(1))
    #expect(abs(pinDrag.targetShift(for: idleHeader, in: collectionView) - stride) < 0.01)

    // Mid-flight commit transfers `idleHeader`'s spring value to `mainHeader` with no jump.
    let preCommitIdleY = try #require(pinDrag.cellSprings[idleHeader]?.value)
    pinDrag.completeDrop(near: source)
    let mainCell = try #require(swappedMainCell)
    #expect(abs(mainCell.frame.minY - preCommitIdleY) < 0.05)
    #expect(mainCell.contentView.alpha == 1)
  }

  @Test func headerCellPrepareForReuseRestoresAlphaAndTransform() {
    let cell = DrawerListHeaderCell(frame: CGRect(x: 0, y: 0, width: 320, height: 44))
    cell.contentView.alpha = 0
    cell.transform = CGAffineTransform(translationX: 0, y: -24)
    cell.prepareForReuse()
    #expect(cell.contentView.alpha == 1)
    #expect(cell.transform == .identity)
  }

  @Test func needsYouSurfacedHiddenRowDisablesPinDragAndDeclinesRowDrop() throws {
    let hidden = makeSession("h", age: 10)
    let normal = makeSession("n", age: 20)
    let state = makeState(sessions: [hidden, normal], attention: ["h"])
    state.sidebarBox.hiddenEntries.withLock { $0[state.sessionKey("h")] = .forever }
    defer { resetShared(state) }

    let model = DrawerListModel.build(
      state: state,
      inputs: makeInputs(),
      liftedID: nil,
      catchUpMounted: false,
      whatsNewMounted: false
    )
    let hiddenRow = try #require(model.rows["h"])
    #expect(!hiddenRow.hidden, "needsYou surfaces the hidden session into the active Unread bucket")
    #expect(!hiddenRow.supportsPinDrag, "Surfaced hidden session must not enable pin drag")
    #expect(model.rows["n"]?.supportsPinDrag == true)

    let rowWithoutPinDrag = DrawerRowInteraction(
      sessionID: "h",
      pinDrag: nil,
      select: {},
      pressed: {},
      menu: { UIMenu() },
      beginDrag: nil,
      lifted: { _ in }
    )
    let coordinator = DrawerRowInteraction.Coordinator(row: rowWithoutPinDrag)
    let dropInteraction = UIDropInteraction(delegate: coordinator)
    let dragItem = UIDragItem(itemProvider: NSItemProvider(object: "n" as NSString))
    dragItem.localObject = DrawerRowInteraction.Coordinator.DraggedPin(id: "n")
    let localDrag = StatusPinTestDragSession(point: .zero)
    localDrag.items = [dragItem]
    let dropSession = StatusPinTestDropSession(localDragSession: localDrag)
    #expect(!coordinator.dropInteraction(dropInteraction, canHandle: dropSession))
  }
}

@MainActor
private final class StatusPinTestCollectionView: UICollectionView {
  var hostedCells: [UICollectionViewCell] = []

  override var visibleCells: [UICollectionViewCell] { hostedCells }

  func clearCells() {
    for cell in hostedCells { cell.removeFromSuperview() }
    hostedCells.removeAll()
  }

  @discardableResult
  func addHeaderCell(kind: DrawerSectionHeaderKind, sectionID: String?, minY: CGFloat, height: CGFloat) -> UICollectionViewCell {
    let cell = UICollectionViewCell(frame: CGRect(x: 0, y: minY, width: bounds.width, height: height))
    let marker = DrawerSectionHeaderTag.MarkerView(frame: CGRect(x: 0, y: 0, width: 1, height: 1))
    marker.kind = kind
    marker.sectionID = sectionID
    cell.contentView.addSubview(marker)
    addSubview(cell)
    hostedCells.append(cell)
    return cell
  }

  func addRowCellWithView(
    sessionID: String,
    minY: CGFloat,
    height: CGFloat
  ) -> (UICollectionViewCell, DrawerRowInteraction.DrawerRowView) {
    let cell = UICollectionViewCell(frame: CGRect(x: 0, y: minY, width: bounds.width, height: height))
    let rowView = DrawerRowInteraction.DrawerRowView(frame: cell.contentView.bounds)
    rowView.sessionID = sessionID
    cell.contentView.addSubview(rowView)
    addSubview(cell)
    hostedCells.append(cell)
    return (cell, rowView)
  }
}

@MainActor
private final class StatusPinTestDragSession: NSObject, UIDragSession {
  var items: [UIDragItem] = []
  var point: CGPoint
  var allowsMoveOperation = true
  var isRestrictedToDraggingApplication = true
  var localContext: Any?

  init(point: CGPoint) { self.point = point }
  func location(in view: UIView) -> CGPoint { point }
  func hasItemsConforming(toTypeIdentifiers typeIdentifiers: [String]) -> Bool { true }
  func canLoadObjects(ofClass aClass: any NSItemProviderReading.Type) -> Bool { false }
}

@MainActor
private final class StatusPinTestDropSession: NSObject, UIDropSession {
  var localDragSession: (any UIDragSession)?
  var progressIndicatorStyle: UIDropSessionProgressIndicatorStyle = .none
  var items: [UIDragItem] { localDragSession?.items ?? [] }
  var allowsMoveOperation: Bool { true }
  var isRestrictedToDraggingApplication: Bool { true }
  nonisolated let progress = Progress(totalUnitCount: 0)

  init(localDragSession: (any UIDragSession)?) { self.localDragSession = localDragSession }
  func location(in view: UIView) -> CGPoint { .zero }
  func hasItemsConforming(toTypeIdentifiers typeIdentifiers: [String]) -> Bool { true }
  func canLoadObjects(ofClass aClass: any NSItemProviderReading.Type) -> Bool { false }
  func loadObjects(ofClass aClass: any NSItemProviderReading.Type, completion: @escaping ([any NSItemProviderReading]) -> Void) -> Progress {
    completion([])
    return progress
  }
}
