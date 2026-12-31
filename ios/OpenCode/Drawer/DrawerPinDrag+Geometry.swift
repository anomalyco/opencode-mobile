import SwiftUI
import UIKit
extension DrawerPinDrag {

  static func untransformedMinY(of cell: UICollectionViewCell) -> CGFloat {
    cell.center.y - cell.bounds.height / 2
  }

  private static func itemKey(for cell: UICollectionViewCell) -> ItemKey? {
    func scan(_ view: UIView) -> ItemKey? {
      if let marker = view as? DrawerSectionHeaderTag.MarkerView {
        return marker.kind == .pinned ? .pinnedHeader : .bodyHeader(marker.sectionID ?? SidebarSectionID.main)
      }
      if let row = view as? DrawerRowInteraction.DrawerRowView, !row.sessionID.isEmpty {
        return .row(row.sessionID)
      }
      for sub in view.subviews {
        if let found = scan(sub) { return found }
      }
      return nil
    }
    return scan(cell.contentView)
  }

  func visibleKeyedCells(in collectionView: UICollectionView) -> [(ItemKey, UICollectionViewCell)] {
    var result: [(ItemKey, UICollectionViewCell)] = []
    for cell in collectionView.visibleCells where cell.window != nil {
      if let key = Self.itemKey(for: cell) {
        result.append((key, cell))
      }
    }
    return result
  }

  func visibleCell(for key: ItemKey, in collectionView: UICollectionView) -> UICollectionViewCell? {
    for cell in collectionView.visibleCells where cell.window != nil {
      if Self.itemKey(for: cell) == key { return cell }
    }
    return nil
  }

  func captureInitialGeometry(in collectionView: UICollectionView) {
    let keyed = visibleKeyedCells(in: collectionView)
    let fallbackHeaderHeight = DrawerTunables.sectionBreak.value == .header
      ? (DrawerTunables.sectionAbove.value + DrawerTunables.sectionHeight.value + DrawerTunables.sectionBelow.value)
      : max(DrawerTunables.sectionGap.value, 1)

    let plan: LayoutPlan
    if let provided = layoutPlan {
      cachedHeaderHeight = provided.current.first(where: { $0.key == .pinnedHeader })?.height
        ?? provided.alternate.first(where: { $0.key == .pinnedHeader })?.height
        ?? provided.current.first(where: { $0.key.isBodyHeader })?.height
        ?? provided.alternate.first(where: { $0.key.isBodyHeader })?.height
        ?? fallbackHeaderHeight
      plan = provided
    } else {
      if let pinnedHdr = keyed.first(where: { $0.0 == .pinnedHeader })?.1 {
        cachedHeaderHeight = pinnedHdr.bounds.height
      } else if let bodyHdr = keyed.first(where: { $0.0.isBodyHeader })?.1 {
        cachedHeaderHeight = bodyHdr.bounds.height
      } else {
        cachedHeaderHeight = fallbackHeaderHeight
      }
      let hasVisibleBodyHeader = keyed.contains(where: { $0.0.isBodyHeader })
      plan = makeFlatLayoutPlan(headerHeight: cachedHeaderHeight, hasVisibleBodyHeader: hasVisibleBodyHeader)
      layoutPlan = plan
    }

    let topAnchor = keyed
      .compactMap { key, cell -> (minY: CGFloat, offset: CGFloat)? in
        guard let offset = plan.currentOffsets[key] else { return nil }
        return (Self.untransformedMinY(of: cell), offset)
      }
      .min(by: { $0.minY < $1.minY })
    applyTopAnchor(topAnchor.map { $0.minY - $0.offset } ?? 0, plan: plan)

    cellSprings.removeAll()
    for (key, cell) in keyed {
      let minY = Self.untransformedMinY(of: cell)
      cellSprings[key] = makeSpring(value: minY, target: minY)
    }
  }

  private func applyTopAnchor(_ topMinY: CGFloat, plan: LayoutPlan) {
    cachedTopMinY = topMinY
    if let firstPinned = pinnedIDs.first, let offset = plan.currentOffsets[.row(firstPinned)] {
      cachedFirstPinnedMinY = topMinY + offset
    } else {
      cachedFirstPinnedMinY = topMinY + cachedHeaderHeight
    }
  }

  private func makeFlatLayoutPlan(headerHeight: CGFloat, hasVisibleBodyHeader: Bool) -> LayoutPlan {
    let stride = rowStride
    let mainHeader = ItemKey.bodyHeader(SidebarSectionID.main)
    let keepsStandaloneHeader = DrawerTunables.sectionBreak.value == .header
      || showsShortcuts
      || hasVisibleBodyHeader

    func slots(pinned: [String], recents: [String]) -> [Slot] {
      var result: [Slot] = []
      if !pinned.isEmpty {
        result.append(Slot(key: .pinnedHeader, height: headerHeight))
        result.append(contentsOf: pinned.map { Slot(key: .row($0), height: stride) })
      }
      if !pinned.isEmpty || keepsStandaloneHeader {
        result.append(Slot(key: mainHeader, height: headerHeight))
      }
      result.append(contentsOf: recents.map { Slot(key: .row($0), height: stride) })
      return result
    }

    let current = slots(pinned: pinnedIDs, recents: recentIDs)
    guard let draggedID = activeSessionID else {
      return LayoutPlan(current: current, alternate: current)
    }
    let alternate: [Slot]
    if startedInPinned {
      var altRecents = recentIDs
      altRecents.insert(draggedID, at: min(max(recentInsertionIndex, 0), altRecents.count))
      alternate = slots(pinned: otherPinnedIDs, recents: altRecents)
    } else {
      alternate = slots(pinned: pinnedIDs + [draggedID], recents: recentIDs.filter { $0 != draggedID })
    }
    return LayoutPlan(current: current, alternate: alternate)
  }

  private func isTopOfListVisible(in collectionView: UICollectionView) -> Bool {
    let visibleTopY = collectionView.contentOffset.y + collectionView.adjustedContentInset.top
    return cachedTopMinY >= visibleTopY - 8
  }

  func evaluateHover(at fingerY: CGFloat, in collectionView: UICollectionView) {
    if let plan = layoutPlan,
       let firstKey = plan.current.first?.key,
       let firstOffset = plan.currentOffsets[firstKey],
       let firstCell = visibleCell(for: firstKey, in: collectionView) {
      applyTopAnchor(Self.untransformedMinY(of: firstCell) - firstOffset, plan: plan)
    }
    let stride = rowStride
    let H_sec = cachedHeaderHeight

    if pinnedIDs.isEmpty && !startedInPinned {
      guard isTopOfListVisible(in: collectionView) else {
        hasRevealedEmptyZone = false
        if hoverTarget != .recent {
          hoverTarget = .recent
          onZoneCrossed?(false)
        }
        return
      }
      let topMinY = cachedTopMinY
      let fullZoneHeight = H_sec + stride

      if fingerY < initialFingerY - 6 || fingerY < topMinY + H_sec * 0.85 {
        hasRevealedEmptyZone = true
      } else if fingerY > initialFingerY + 18 && hoverTarget == .recent {
        hasRevealedEmptyZone = false
      }

      let enterY = min(topMinY + fullZoneHeight + 8, initialFingerY - 14)
      let exitY = max(enterY + 18, topMinY + fullZoneHeight + 24)
      switch hoverTarget {
      case .recent:
        if hasRevealedEmptyZone && fingerY <= enterY {
          hoverTarget = .pinned(0)
          onZoneCrossed?(true)
        }
      case .pinned:
        if fingerY > exitY {
          hoverTarget = .recent
          onZoneCrossed?(false)
        }
      }
      return
    }

    let firstPinY = cachedFirstPinnedMinY
    let maxK = otherPinnedIDs.count
    let initialPinnedBottomY = firstPinY + CGFloat(pinnedIDs.count) * stride
    let visibleTopY = collectionView.contentOffset.y + collectionView.adjustedContentInset.top
    let isPinnedBandReachable = initialPinnedBottomY + H_sec * 0.45 >= visibleTopY

    switch hoverTarget {
    case .recent:
      let enterY = startedInPinned
        ? max(firstPinY + stride * 0.6, initialPinnedBottomY - stride * 0.15)
        : initialPinnedBottomY + H_sec * 0.45
      if isPinnedBandReachable && fingerY <= enterY {
        let k = Self.slotIndex(for: fingerY, firstPinY: firstPinY, stride: stride, maxK: maxK, currentK: nil)
        hoverTarget = .pinned(k)
        onZoneCrossed?(true)
      }
    case let .pinned(currentK):
      let exitY = startedInPinned
        ? initialPinnedBottomY + H_sec * 0.60
        : initialPinnedBottomY + stride + H_sec * 0.45
      if (!startedInPinned && !isPinnedBandReachable) || fingerY > exitY {
        hoverTarget = .recent
        onZoneCrossed?(false)
      } else {
        let k = Self.slotIndex(for: fingerY, firstPinY: firstPinY, stride: stride, maxK: maxK, currentK: currentK)
        if k != currentK {
          hoverTarget = .pinned(k)
          onSlotChanged?()
        }
      }
    }
  }

  /// The pinned slot under the finger, held at `currentK` within a few
  /// points of its edges. A non-finite position (a cell or drag location
  /// mid-teardown) keeps the current slot instead of trapping in `Int(_:)`.
  static func slotIndex(
    for fingerY: CGFloat,
    firstPinY: CGFloat,
    stride: CGFloat,
    maxK: Int,
    currentK: Int?
  ) -> Int {
    guard maxK > 0, stride > 1 else { return 0 }
    let slot = floor((fingerY - firstPinY) / stride)
    guard slot.isFinite else { return currentK ?? 0 }
    let raw = Int(max(min(slot, CGFloat(maxK)), -1))
    let candidate = min(max(raw, 0), maxK)
    guard let currentK, candidate != currentK else { return candidate }
    let hysteresis: CGFloat = 5
    if candidate < currentK {
      let boundary = firstPinY + CGFloat(currentK) * stride
      if fingerY > boundary - hysteresis { return currentK }
    } else {
      let boundary = firstPinY + CGFloat(currentK + 1) * stride
      if fingerY < boundary + hysteresis { return currentK }
    }
    return candidate
  }

  // MARK: - Target Shifts & Spring Stepping

  private func targetEmptyZoneOpenHeight() -> CGFloat {
    guard pinnedIDs.isEmpty, !startedInPinned, !isCancellingEmptyZone, hasRevealedEmptyZone else { return 0 }
    if let collectionView = activeCollectionView, !isTopOfListVisible(in: collectionView) {
      return 0
    }
    return cachedHeaderHeight + rowStride
  }

  func targetShift(for key: ItemKey, in collectionView: UICollectionView) -> CGFloat {
    guard let draggedID = activeSessionID, let plan = layoutPlan else { return 0 }
    let stride = rowStride
    let H_sec = cachedHeaderHeight

    // Empty pins while still hovering in the body: open the drop zone above
    // every body header and row (including Hidden).
    if pinnedIDs.isEmpty, !startedInPinned, hoverTarget == .recent {
      if key == .pinnedHeader || key == .row(draggedID) { return 0 }
      return targetEmptyZoneOpenHeight()
    }

    // Same-zone hover: body items stay put; pinned rows reorder in place.
    if !startedInPinned, hoverTarget == .recent {
      return 0
    }
    if startedInPinned, case let .pinned(k) = hoverTarget {
      guard case let .row(id) = key else { return 0 }
      let p = pinnedIDs.firstIndex(of: draggedID) ?? 0
      if id == draggedID {
        return CGFloat(k - p) * stride
      }
      guard let origIdx = pinnedIDs.firstIndex(of: id) else { return 0 }
      let otherIdx = origIdx < p ? origIdx : origIdx - 1
      let newIdx = otherIdx < k ? otherIdx : otherIdx + 1
      return CGFloat(newIdx - origIdx) * stride
    }

    // Cross-zone hover: pinning an unpinned row.
    if !startedInPinned, case let .pinned(k) = hoverTarget {
      switch key {
      case .pinnedHeader:
        return 0
      case let .row(id) where id == draggedID:
        guard let cell = visibleCell(for: key, in: collectionView) else { return 0 }
        let destY = pinnedIDs.isEmpty
          ? (cachedTopMinY + H_sec)
          : (cachedFirstPinnedMinY + CGFloat(k) * stride)
        return destY - Self.untransformedMinY(of: cell)
      case let .row(id):
        if let pinIdx = otherPinnedIDs.firstIndex(of: id) {
          return pinIdx >= k ? stride : 0
        }
        return plan.crossZoneBodyShift(for: key, draggedID: draggedID)
      case .bodyHeader:
        return plan.crossZoneBodyShift(for: key, draggedID: draggedID)
      }
    }

    // Cross-zone hover: unpinning a pinned row.
    let p = pinnedIDs.firstIndex(of: draggedID) ?? 0
    switch key {
    case .pinnedHeader:
      return otherPinnedIDs.isEmpty ? -H_sec * 0.25 : 0
    case let .row(id) where id == draggedID:
      guard let cell = visibleCell(for: key, in: collectionView) else { return 0 }
      let targetOffset = plan.alternateOffsets[.row(draggedID)]
        ?? plan.currentOffsets[.row(draggedID)]
        ?? 0
      return slotMinY(at: targetOffset, in: collectionView) - Self.untransformedMinY(of: cell)
    case let .row(id):
      if let origPinIdx = pinnedIDs.firstIndex(of: id) {
        return origPinIdx > p ? -stride : 0
      }
      return plan.crossZoneBodyShift(for: key, draggedID: draggedID)
    case .bodyHeader:
      return plan.crossZoneBodyShift(for: key, draggedID: draggedID)
    }
  }

  func slotMinY(at targetOffset: CGFloat, in collectionView: UICollectionView) -> CGFloat {
    guard let plan = layoutPlan else { return cachedTopMinY + targetOffset }
    let draggedKey = activeSessionID.map(ItemKey.row)
    var best: (distance: CGFloat, minY: CGFloat, offset: CGFloat)?
    for (key, cell) in visibleKeyedCells(in: collectionView) where key != draggedKey {
      guard let offset = plan.currentOffsets[key] else { continue }
      let distance = abs(offset - targetOffset)
      if best == nil || distance < best!.distance {
        best = (distance, Self.untransformedMinY(of: cell), offset)
      }
    }
    if let best {
      return best.minY + (targetOffset - best.offset)
    }
    return cachedTopMinY + targetOffset
  }

  func retargetSprings(in collectionView: UICollectionView) {
    if !hasCommittedDrop {
      emptyZoneSpring.retarget(to: targetEmptyZoneOpenHeight())
      hoverSpring.retarget(to: hoverTarget != .recent ? 1 : 0)
    } else if isCancellingEmptyZone {
      emptyZoneSpring.retarget(to: 0)
      hoverSpring.retarget(to: 0)
    }
    for (key, cell) in visibleKeyedCells(in: collectionView) {
      let baseMinY = Self.untransformedMinY(of: cell)
      let targetY = hasCommittedDrop ? baseMinY : baseMinY + targetShift(for: key, in: collectionView)
      if cellSprings[key] != nil {
        cellSprings[key]!.retarget(to: targetY)
      } else {
        cellSprings[key] = makeSpring(value: baseMinY, target: targetY)
      }
    }
  }

  func syncCellsWithoutStepping(in collectionView: UICollectionView) {
    retargetSprings(in: collectionView)
    let activeKeys = Set(visibleKeyedCells(in: collectionView).map(\.0))
    for cell in collectionView.visibleCells where cell.window != nil {
      guard let key = Self.itemKey(for: cell), activeKeys.contains(key), let spring = cellSprings[key] else {
        if !cell.transform.isIdentity { cell.transform = .identity }
        if cell.contentView.alpha != 1 { cell.contentView.alpha = 1 }
        continue
      }
      let ty = spring.value - Self.untransformedMinY(of: cell)
      cell.transform = abs(ty) > 0.02 ? CGAffineTransform(translationX: 0, y: ty) : .identity
      if cell.contentView.alpha != 1 { cell.contentView.alpha = 1 }
    }
  }

  func step(tick: MotionDisplayLink.Tick) -> MotionDisplayLink.Action {
    guard let collectionView = activeCollectionView, ViewVisibilityObserver.isShown(collectionView) else {
      DrawerRowInteraction.Coordinator.cancelAllHeld()
      resetAllCellsAndCleanup()
      return .stop
    }
    if stepLiftedRow(dt: tick.dt, in: collectionView), !isDisplayLinkRunning {
      return .stop
    }
    retargetSprings(in: collectionView)

    var preStepValues: [String: CGFloat] = [:]
    if Self.isTraced {
      for (key, spring) in cellSprings {
        if case let .row(id) = key, id != activeSessionID {
          preStepValues[id] = spring.value
        }
      }
    }

    _ = emptyZoneSpring.step(dt: tick.dt)
    _ = hoverSpring.step(dt: tick.dt)

    let keyedCells = visibleKeyedCells(in: collectionView)
    let keyedSet = Set(keyedCells.map { ObjectIdentifier($0.1) })
    for cell in collectionView.visibleCells where !keyedSet.contains(ObjectIdentifier(cell)) {
      if !cell.transform.isIdentity { cell.transform = .identity }
      if cell.contentView.alpha != 1 { cell.contentView.alpha = 1 }
    }

    for (key, cell) in keyedCells {
      let baseMinY = Self.untransformedMinY(of: cell)
      if cellSprings[key] == nil {
        cellSprings[key] = makeSpring(value: baseMinY, target: baseMinY)
      }
      // The lifted row's hidden cell follows the finger while dragging so its
      // UIDropInteraction is always the hit-tested drop target across gaps,
      // headers, and the empty-pins drop zone.
      if case let .row(id) = key, id == activeSessionID, !hasCommittedDrop {
        let targetY = isLandingPlatter ? cellSprings[key]!.target : (lastFingerY - cell.bounds.height / 2)
        cellSprings[key]!.value = targetY
        cellSprings[key]!.velocity = 0
        collectionView.bringSubviewToFront(cell)
      } else {
        _ = cellSprings[key]!.step(dt: tick.dt)
      }
      let ty = cellSprings[key]!.value - baseMinY
      cell.transform = abs(ty) > 0.02 ? CGAffineTransform(translationX: 0, y: ty) : .identity
      if key == .pinnedHeader, startedInPinned, otherPinnedIDs.isEmpty, !hasCommittedDrop {
        cell.contentView.alpha = CGFloat(min(max(hoverSpring.value, 0), 1))
      } else if !hasCommittedDrop, layoutPlan?.isRemovedNonReplacedBodyHeader(key) == true {
        let progress = startedInPinned ? hoverSpring.value : (1 - hoverSpring.value)
        cell.contentView.alpha = CGFloat(min(max(progress, 0), 1))
      } else if cell.contentView.alpha != 1 {
        cell.contentView.alpha = 1
      }
    }

    updateEmptyZoneView(in: collectionView)
    recordFollowFrame(in: collectionView)
    updateFingerMarker(in: collectionView.window)
    recordTraceFrame(in: collectionView, dt: tick.dt, preStepValues: preStepValues)

    if hasCommittedDrop, !isLandingPlatter, !drawsLiftedRow, allSpringsSettled(in: collectionView) {
      resetAllCellsAndCleanup()
      return .stop
    }
    return .continue
  }

  func allSpringsSettled(in collectionView: UICollectionView) -> Bool {
    if !emptyZoneSpring.isSettled { return false }
    for (key, _) in visibleKeyedCells(in: collectionView) {
      if let spring = cellSprings[key], !spring.isSettled { return false }
    }
    return true
  }

  private func updateEmptyZoneView(in collectionView: UICollectionView) {
    let shouldShow = pinnedIDs.isEmpty && !startedInPinned
      && (!hasCommittedDrop || isCancellingEmptyZone)
      && (emptyZoneSpring.value > 0.5 || emptyZoneSpring.target > 0.5)

    guard shouldShow else {
      emptyZoneHostingController?.view.isHidden = true
      return
    }

    let fullHeight = max(cachedHeaderHeight + rowStride, 1)
    let rootView = DrawerEmptyPinDropZone(
      openProgress: min(max(emptyZoneSpring.value / fullHeight, 0), 1),
      hoverProgress: min(max(hoverSpring.value, 0), 1),
      headerHeight: cachedHeaderHeight,
      reducedMotion: reducedMotion
    )

    let host: UIHostingController<DrawerEmptyPinDropZone>
    if let existing = emptyZoneHostingController {
      existing.rootView = rootView
      host = existing
    } else {
      let created = UIHostingController(rootView: rootView)
      created.view.backgroundColor = .clear
      created.view.clipsToBounds = true
      created.view.isUserInteractionEnabled = false
      emptyZoneHostingController = created
      host = created
    }

    if host.view.superview !== collectionView {
      collectionView.addSubview(host.view)
    }
    host.view.isHidden = false
    host.view.frame = CGRect(
      x: 0,
      y: cachedTopMinY,
      width: collectionView.bounds.width,
      height: max(emptyZoneSpring.value, 1)
    )
  }

  // MARK: - Per-Frame Motion Trace

  func resetTrace(in collectionView: UICollectionView) {
    guard Self.isTraced else { return }
    frameCount = 0
    maxSingleFrameDelta = 0
    maxStepChange = 0
    maxZoneJump = 0
    maxCommitJump = 0
    maxDisplacement = 0
    initialRowY.removeAll()
    lastRowY.removeAll()
    lastRowStep.removeAll()
    for (key, cell) in visibleKeyedCells(in: collectionView) {
      if case let .row(id) = key, id != activeSessionID {
        let y = cell.frame.minY
        initialRowY[id] = y
        lastRowY[id] = y
        lastRowStep[id] = 0
      }
    }
    updateTraceSummary()
  }

  private func recordTraceFrame(
    in collectionView: UICollectionView,
    dt: CGFloat,
    preStepValues: [String: CGFloat]
  ) {
    guard Self.isTraced else { return }
    frameCount += 1
    let n = max(dt * 60, 0.25)
    for (key, cell) in visibleKeyedCells(in: collectionView) {
      guard case let .row(id) = key, id != activeSessionID else { continue }
      let y = cell.frame.minY
      if let initial = initialRowY[id] {
        maxDisplacement = max(maxDisplacement, abs(y - initial))
      } else {
        initialRowY[id] = y
      }
      let springValue = cellSprings[key]?.value ?? y
      let renderMismatch = abs(y - springValue)
      if let prevY = lastRowY[id] {
        let rawDelta = abs(y - prevY)
        maxSingleFrameDelta = max(maxSingleFrameDelta, rawDelta)
        let preStep = preStepValues[id] ?? prevY
        let stateDiscontinuity = max(abs(preStep - prevY), renderMismatch)
        maxZoneJump = max(maxZoneJump, stateDiscontinuity)
        let step = (y - prevY) / n
        if let prevStep = lastRowStep[id] {
          maxStepChange = max(maxStepChange, abs(step - prevStep))
        }
        lastRowStep[id] = step
      } else {
        maxZoneJump = max(maxZoneJump, renderMismatch)
      }
      lastRowY[id] = y
    }
    updateTraceSummary()
  }

  func updateTraceSummary() {
    guard Self.isTraced else { return }
    let discontinuityMax = max(maxCommitJump, maxZoneJump)
    let hoverDesc: String = switch hoverTarget {
    case let .pinned(k): "pinned(\(k))"
    case .recent: "recent"
    }
    updateFollowSummary()
    traceSummary = String(
      format: "frames=%d maxJump=%.2f maxSingleFrameDelta=%.2f maxCommitJump=%.2f maxZoneJump=%.2f maxStepChange=%.2f maxDisplacement=%.2f hover=%@ startedPinned=%d lastY=%.1f",
      frameCount,
      discontinuityMax,
      maxSingleFrameDelta,
      maxCommitJump,
      maxZoneJump,
      maxStepChange,
      maxDisplacement,
      hoverDesc,
      startedInPinned ? 1 : 0,
      lastFingerY
    ) + followSummary
  }
}
