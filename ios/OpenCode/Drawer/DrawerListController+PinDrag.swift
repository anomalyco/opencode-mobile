import UIKit

extension DrawerListController {
  /// Builds the `current` and `alternate` (dragged session toggled in or out of
  /// Pinned) vertical slot plans for `DrawerPinDrag`, using
  /// `SidebarProjection` as the single source of truth.
  static func makePinDragLayoutPlan(
    sessionID: String,
    state: HomeFeature.State,
    model: DrawerListModel,
    inputs: DrawerListInputs,
    hasLeadingShortcuts: Bool,
    rowStride: CGFloat,
    traits: UITraitCollection,
    now: Date = .now
  ) -> DrawerPinDrag.LayoutPlan {
    let style = model.style
    let currentItems = (model.sections[.pinned] ?? []) + (model.sections[.recents] ?? [])
    let currentSlots = pinDragSlots(
      items: currentItems,
      headers: model.headers,
      rows: model.rows,
      hiddenIDs: nil,
      style: style,
      rowStride: rowStride,
      traits: traits
    )

    let prefix = state.server.persistenceID + "|"
    var toggledPinnedIDs = state.pinnedSessionKeys.compactMap {
      $0.hasPrefix(prefix) ? String($0.dropFirst(prefix.count)) : nil
    }
    if toggledPinnedIDs.contains(sessionID) {
      toggledPinnedIDs.removeAll { $0 == sessionID }
    } else {
      toggledPinnedIDs.append(sessionID)
    }

    let alternateProjection = state.sidebarProjection(
      selectedSessionID: inputs.selectedSessionID,
      serverCount: inputs.serverCount,
      hasLeadingShortcuts: hasLeadingShortcuts,
      now: now,
      pinnedIDsOverride: toggledPinnedIDs
    )
    let alternateSections = DrawerListModel.visibleSectionItems(
      from: alternateProjection,
      style: style,
      hasLeadingShortcuts: hasLeadingShortcuts
    )
    let alternateHiddenIDs = Set(alternateProjection.rows.lazy.filter(\.isHidden).map(\.session.id))
    let alternateSlots = pinDragSlots(
      items: alternateSections.pinned + alternateSections.recents,
      headers: alternateProjection.headers,
      rows: model.rows,
      hiddenIDs: alternateHiddenIDs,
      style: style,
      rowStride: rowStride,
      traits: traits
    )

    return DrawerPinDrag.LayoutPlan(current: currentSlots, alternate: alternateSlots)
  }

  private static func pinDragSlots(
    items: [DrawerListItem],
    headers: [String: DrawerListHeader],
    rows: [String: DrawerListRow],
    hiddenIDs: Set<String>?,
    style: DrawerListStyle,
    rowStride: CGFloat,
    traits: UITraitCollection
  ) -> [DrawerPinDrag.Slot] {
    items.compactMap { item in
      switch item {
      case .header(.pinned):
        let height = DrawerListHeaderCell.height(for: headers[SidebarSectionID.pinned], style: style, traits: traits)
        return .init(key: .pinnedHeader, height: height)
      case .header(.recents):
        let height = DrawerListHeaderCell.height(for: headers[SidebarSectionID.main], style: style, traits: traits)
        return .init(key: .bodyHeader(SidebarSectionID.main), height: height)
      case let .groupHeader(id):
        let height = DrawerListHeaderCell.height(for: headers[id], style: style, traits: traits)
        return .init(key: .bodyHeader(id), height: height)
      case let .session(id):
        let row = rows[id]
        let isHidden = hiddenIDs?.contains(id) ?? (row?.hidden == true)
        let height: CGFloat
        if isHidden, let row {
          height = DrawerListSessionCell.height(for: row, traits: traits)
        } else {
          height = rowStride
        }
        return .init(key: .row(id), height: height)
      case .catchUp, .whatsNew, .deletionError, .empty, .footer, .archived, .ghost, .serverNote:
        return nil
      }
    }
  }
}
