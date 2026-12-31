import UIKit

/// Actions wired to a `DrawerListHeaderCell` (the cell never holds a store).
struct DrawerListHeaderActions {
  var toggleCollapse: () -> Void = {}
  var openOptions: () -> Void = {}
  var addSession: () -> Void = {}
  var contextMenu: () -> UIMenu? = { nil }
}

/// A collapsible sidebar section or project header, matching OpenCode Desktop's
/// `section_head.rs` and `project_head.rs` scaled to iOS 44 pt touch targets.
///
/// Every header band shares the 1-line session row height (`style.rowHeight`)
/// so toggling `Group by` never jumps the first header or its `List options`
/// button. When `showsOptionsButton` is true and a collapsed status mark is
/// present, the mark sits on the rows' trailing status column and the options
/// button steps left beside it; headers without the options button keep their
/// trailing action anchored in place.
final class DrawerListHeaderCell: UICollectionViewCell, UIContextMenuInteractionDelegate {
  private let tapButton = UIButton(type: .custom)
  private let tile = DrawerListProjectTile()
  private let folderIcon = UIImageView()
  private let label = UILabel()
  private let countBadge = UIView()
  private let countLabel = UILabel()
  private let dot = UIView()
  private let ring = DrawerListActivityRing()
  private let optionsButton = UIButton(type: .system)
  private let addButton = UIButton(type: .system)
  private let hairline = UIView()
  private let marker = DrawerSectionHeaderTag.MarkerView()

  private var header: DrawerListHeader?
  private var style = DrawerListStyle()
  private var actions = DrawerListHeaderActions()
  private var asHeader = true
  private var isHairline = false
  private var reducedMotion = false

  static let dotDiameter: CGFloat = 8
  static let badgeHeight: CGFloat = 18
  static let hitSize: CGFloat = 44

  override init(frame: CGRect) {
    super.init(frame: frame)
    marker.isUserInteractionEnabled = false
    marker.accessibilityElementsHidden = true
    contentView.addSubview(marker)

    tapButton.backgroundColor = .clear
    tapButton.addAction(UIAction { [weak self] _ in
      guard let self, self.header?.isCollapsible == true else { return }
      self.actions.toggleCollapse()
    }, for: .touchUpInside)
    contentView.addSubview(tapButton)

    tile.isUserInteractionEnabled = false
    tile.isHidden = true
    contentView.addSubview(tile)

    folderIcon.contentMode = .scaleAspectFit
    folderIcon.tintColor = .secondaryLabel
    folderIcon.isUserInteractionEnabled = false
    folderIcon.isHidden = true
    contentView.addSubview(folderIcon)

    label.numberOfLines = 1
    label.lineBreakMode = .byTruncatingTail
    label.isUserInteractionEnabled = false
    contentView.addSubview(label)

    countBadge.layer.cornerCurve = .continuous
    countBadge.layer.cornerRadius = Self.badgeHeight / 2
    countBadge.isUserInteractionEnabled = false
    countBadge.isHidden = true
    countLabel.textAlignment = .center
    countLabel.numberOfLines = 1
    countBadge.addSubview(countLabel)
    contentView.addSubview(countBadge)

    dot.layer.cornerRadius = Self.dotDiameter / 2
    dot.isUserInteractionEnabled = false
    dot.isHidden = true
    contentView.addSubview(dot)

    ring.isUserInteractionEnabled = false
    ring.isHidden = true
    contentView.addSubview(ring)

    var optionsCfg = UIButton.Configuration.plain()
    optionsCfg.image = Self.slidersImage
    optionsCfg.baseForegroundColor = .secondaryLabel
    optionsCfg.contentInsets = .zero
    optionsButton.configuration = optionsCfg
    optionsButton.tintColor = .secondaryLabel
    optionsButton.accessibilityLabel = "List options"
    optionsButton.accessibilityIdentifier = "drawer-list-options"
    optionsButton.addAction(UIAction { [weak self] _ in self?.actions.openOptions() }, for: .touchUpInside)
    optionsButton.isHidden = true
    contentView.addSubview(optionsButton)

    let addConfig = UIImage.SymbolConfiguration(pointSize: 13.5, weight: .medium)
    addButton.setImage(UIImage(systemName: "plus", withConfiguration: addConfig), for: .normal)
    addButton.tintColor = .secondaryLabel
    addButton.accessibilityLabel = "New session in project"
    addButton.addAction(UIAction { [weak self] _ in self?.actions.addSession() }, for: .touchUpInside)
    addButton.isHidden = true
    contentView.addSubview(addButton)

    hairline.isHidden = true
    contentView.addSubview(hairline)

    contentView.addInteraction(UIContextMenuInteraction(delegate: self))
    isAccessibilityElement = false

    registerForTraitChanges([UITraitPreferredContentSizeCategory.self, UITraitLegibilityWeight.self]) { (cell: Self, _) in
      cell.applyTypography()
    }
  }

  @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

  override func prepareForReuse() {
    super.prepareForReuse()
    contentView.alpha = 1
    transform = .identity
    tile.prepareForReuse()
    ring.isSpinning = false
  }

  /// Legacy two-kind convenience used for ghost/default headers.
  func configure(kind: DrawerSectionHeaderKind, style: DrawerListStyle) {
    let fallback = DrawerListHeader(
      id: kind == .pinned ? SidebarSectionID.pinned : SidebarSectionID.main,
      role: kind == .pinned ? .pinned : .main,
      markerKind: kind,
      title: kind == .pinned ? "Pinned" : "Recent",
      isCollapsible: false,
      isCollapsed: false,
      collapsedCount: nil,
      spacingAbove: style.sectionAbove
    )
    configure(fallback, style: style, reducedMotion: false, increasedContrast: false, iconClient: tile.client, actions: DrawerListHeaderActions())
  }

  func configure(
    _ header: DrawerListHeader,
    style: DrawerListStyle,
    reducedMotion: Bool,
    increasedContrast: Bool,
    iconClient: ProjectIconClient,
    actions: DrawerListHeaderActions
  ) {
    self.header = header
    self.style = style
    self.reducedMotion = reducedMotion
    self.actions = actions

    marker.kind = header.role == .pinned ? .pinned : .recents
    marker.sectionID = header.id
    if marker.superview == nil { contentView.addSubview(marker) }

    let isLegacyBreak = style.sectionBreak != .header && (header.role == .pinned || header.role == .main) && !header.showsOptionsButton
    asHeader = !isLegacyBreak
    isHairline = isLegacyBreak && style.sectionBreak == .hairline
    hairline.isHidden = !isHairline
    hairline.backgroundColor = ThemePalette.uiBorder

    tapButton.isHidden = !asHeader
    tapButton.isUserInteractionEnabled = asHeader && header.isCollapsible
    label.isHidden = !asHeader

    switch (asHeader, header.leading) {
    case let (true, .project(project)):
      tile.isHidden = false
      folderIcon.isHidden = true
      tile.client = iconClient
      tile.reducedMotion = reducedMotion
      tile.increasedContrast = increasedContrast
      let side = DrawerListProjectTile.side(base: style.row.projectIconSize, category: traitCollection.preferredContentSizeCategory)
      if let server = header.server {
        tile.configure(project: project, server: server, muted: false, side: side, style: style.row.projectTile)
      }
    case (true, .noProjectFolder):
      tile.isHidden = true
      folderIcon.isHidden = false
      folderIcon.image = UIImage(systemName: "folder", withConfiguration: UIImage.SymbolConfiguration(pointSize: 14, weight: .regular))
    default:
      tile.isHidden = true
      folderIcon.isHidden = true
    }

    if asHeader, let count = header.collapsedCount, count > 0 {
      countBadge.isHidden = false
      countLabel.text = "\(count)"
      countBadge.backgroundColor = UIColor.label.withAlphaComponent(increasedContrast ? 0.14 : 0.08)
      countLabel.textColor = increasedContrast ? .label : .secondaryLabel
    } else {
      countBadge.isHidden = true
    }

    let status = asHeader ? header.status : .none
    ring.isHidden = status != .running
    ring.isSpinning = status == .running && !reducedMotion
    ring.opaqueTail = UIAccessibility.isReduceTransparencyEnabled || increasedContrast
    switch status {
    case .attention:
      dot.isHidden = false
      dot.backgroundColor = .systemOrange
    case .failed:
      dot.isHidden = false
      dot.backgroundColor = .systemRed
    case .unread:
      dot.isHidden = false
      dot.backgroundColor = UIColor.label.withAlphaComponent(increasedContrast ? 1 : 0.82)
    case .running, .none:
      dot.isHidden = true
    }

    optionsButton.isHidden = !asHeader || !header.showsOptionsButton
    addButton.isHidden = !asHeader || !header.showsAddButton
    addButton.accessibilityLabel = "New session in \(header.title)"
    addButton.accessibilityIdentifier = "drawer-project-add-\(header.id)"

    // Clip only headers that own the options button (matching Desktop #77096).
    contentView.clipsToBounds = asHeader && header.showsOptionsButton

    tapButton.accessibilityLabel = header.title
    tapButton.accessibilityTraits = header.isCollapsible ? [.header, .button] : [.header]
    var valueParts: [String] = []
    if header.isCollapsible { valueParts.append(header.isCollapsed ? "Collapsed" : "Expanded") }
    if let count = header.collapsedCount, count > 0 {
      valueParts.append(count == 1 ? "1 hidden session" : "\(count) hidden sessions")
    }
    tapButton.accessibilityValue = valueParts.joined(separator: ", ")
    tapButton.accessibilityIdentifier = switch header.role {
    case .pinned: "drawer-section-pinned"
    case .main: "drawer-section-recents"
    default: "drawer-section-\(header.id)"
    }

    var a11y: [Any] = asHeader ? [tapButton] : []
    if !optionsButton.isHidden { a11y.append(optionsButton) }
    if !addButton.isHidden { a11y.append(addButton) }
    accessibilityElements = a11y

    applyTypography()
  }

  private func applyTypography() {
    guard let header else { return }
    let isProjectRow: Bool = if case .project = header.role { true } else { false }
    let font = DrawerListFonts.font(.subheadline, weight: .medium, traits: traitCollection)
    let color: UIColor = isProjectRow ? .label.withAlphaComponent(0.88) : style.sectionTone.uiColor
    var attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color]
    if style.headerTracking > 0 { attributes[.kern] = style.headerTracking }
    // Sentence case everywhere: never uppercase section headers.
    label.attributedText = NSAttributedString(string: header.title, attributes: attributes)
    countLabel.font = DrawerListFonts.monospacedDigits(DrawerListFonts.font(.caption2, weight: .medium, traits: traitCollection))
    setNeedsLayout()
  }

  static func bandHeight(style: DrawerListStyle, traits: UITraitCollection) -> CGFloat {
    let font = DrawerListFonts.font(.subheadline, weight: .medium, traits: traits)
    return max(style.rowHeight, ceil(font.lineHeight) + 8)
  }

  static func height(for header: DrawerListHeader?, style: DrawerListStyle, traits: UITraitCollection) -> CGFloat {
    if let header {
      let isLegacyBreak = style.sectionBreak != .header && (header.role == .pinned || header.role == .main) && !header.showsOptionsButton
      if isLegacyBreak { return max(style.sectionGap, 1) }
      return header.spacingAbove + bandHeight(style: style, traits: traits)
    }
    return style.sectionBreak == .header
      ? style.sectionAbove + bandHeight(style: style, traits: traits)
      : max(style.sectionGap, 1)
  }

  static func height(style: DrawerListStyle, traits: UITraitCollection) -> CGFloat {
    height(for: nil, style: style, traits: traits)
  }

  override func preferredLayoutAttributesFitting(_ attributes: UICollectionViewLayoutAttributes) -> UICollectionViewLayoutAttributes {
    let fitted = attributes.copy() as! UICollectionViewLayoutAttributes
    fitted.size.height = Self.height(for: header, style: style, traits: traitCollection)
    return fitted
  }

  override func layoutSubviews() {
    super.layoutSubviews()
    let bounds = contentView.bounds
    if marker.superview != nil { marker.frame = CGRect(x: 0, y: 0, width: 1, height: 1) }
    let rtl = effectiveUserInterfaceLayoutDirection == .rightToLeft
    func place(_ view: UIView, _ frame: CGRect) {
      view.frame = rtl ? CGRect(x: bounds.width - frame.maxX, y: frame.minY, width: frame.width, height: frame.height) : frame
    }
    let leading = style.rowEdge + style.textInset
    guard asHeader, let header else {
      let width = max(0, bounds.width - leading - style.rowEdge)
      let scale = max(traitCollection.displayScale, 1)
      let y = ((bounds.height - 1 / scale) / 2 * scale).rounded() / scale
      place(hairline, CGRect(x: leading, y: y, width: width, height: 1 / scale))
      return
    }

    let bandY = header.spacingAbove
    let bandH = max(0, bounds.height - bandY)
    let isProjectRow: Bool = if case .project = header.role { true } else { false }
    // Section headers sit close to their first row (matching Desktop's tight
    // header-to-row gap) while keeping the full 44 pt touch band.
    let midY: CGFloat = isProjectRow
      ? (bandY + bandH / 2)
      : max(bandY + bandH / 2, bounds.height - max(14, ceil(label.font.lineHeight) / 2 + 4))
    // Align with the session rows' trailing status column.
    let statusSlot = DrawerListSessionCell.indicatorSize
    let statusCenterX = bounds.width - style.rowEdge - style.trailingInset - statusSlot / 2
    let hasStatus = !dot.isHidden || !ring.isHidden

    var trailingEdge = bounds.width - style.rowEdge - style.trailingInset
    if !optionsButton.isHidden {
      let btnY = max(0, bounds.height - Self.hitSize)
      let glyphShift = max(0, midY - (btnY + Self.hitSize / 2))
      if var cfg = optionsButton.configuration, cfg.contentInsets.top != glyphShift * 2 {
        cfg.contentInsets = NSDirectionalEdgeInsets(top: glyphShift * 2, leading: 0, bottom: 0, trailing: 0)
        optionsButton.configuration = cfg
      }
      if hasStatus {
        placeStatus(centerX: statusCenterX, midY: midY, place: place)
        let optCenterX = statusCenterX - 28
        place(optionsButton, CGRect(x: optCenterX - Self.hitSize / 2, y: btnY, width: Self.hitSize, height: Self.hitSize))
        trailingEdge = optCenterX - 16
      } else {
        place(optionsButton, CGRect(x: statusCenterX - Self.hitSize / 2, y: btnY, width: Self.hitSize, height: Self.hitSize))
        trailingEdge = statusCenterX - 16
      }
    } else if !addButton.isHidden {
      place(addButton, CGRect(x: statusCenterX - Self.hitSize / 2, y: midY - Self.hitSize / 2, width: Self.hitSize, height: Self.hitSize))
      if hasStatus {
        let markCenterX = statusCenterX - 26
        placeStatus(centerX: markCenterX, midY: midY, place: place)
        trailingEdge = markCenterX - 14
      } else {
        trailingEdge = statusCenterX - 16
      }
    } else if hasStatus {
      placeStatus(centerX: statusCenterX, midY: midY, place: place)
      trailingEdge = statusCenterX - statusSlot / 2 - 6
    }

    var x = leading
    if !tile.isHidden {
      place(tile, CGRect(x: x, y: midY - tile.side / 2, width: tile.side, height: tile.side))
      x += tile.side + style.row.projectIconGap
    } else if !folderIcon.isHidden {
      let side = DrawerListProjectTile.side(base: style.row.projectIconSize, category: traitCollection.preferredContentSizeCategory)
      place(folderIcon, CGRect(x: x, y: midY - side / 2, width: side, height: side))
      x += side + style.row.projectIconGap
    }

    var badgeW: CGFloat = 0
    var badgeH: CGFloat = Self.badgeHeight
    if !countBadge.isHidden {
      badgeH = max(Self.badgeHeight, ceil(countLabel.font.lineHeight) + 4)
      let textW = ceil(countLabel.sizeThatFits(CGSize(width: 120, height: badgeH)).width)
      badgeW = max(badgeH, textW + 10)
      countBadge.layer.cornerRadius = badgeH / 2
    }
    let badgeReserve = badgeW > 0 ? badgeW + 6 : 0
    let maxLabelW = max(0, trailingEdge - x - badgeReserve)
    let labelSize = label.sizeThatFits(CGSize(width: maxLabelW, height: bandH))
    let labelW = min(ceil(labelSize.width), maxLabelW)
    let labelH = ceil(labelSize.height)
    place(label, CGRect(x: x, y: midY - labelH / 2, width: labelW, height: labelH))
    label.textAlignment = rtl ? .right : .left

    if badgeW > 0 {
      place(countBadge, CGRect(x: x + labelW + 6, y: midY - badgeH / 2, width: badgeW, height: badgeH))
      countLabel.frame = countBadge.bounds
    }

    let tapMaxX = (!optionsButton.isHidden || !addButton.isHidden) ? max(leading, trailingEdge - 4) : bounds.width - style.rowEdge
    place(tapButton, CGRect(x: style.rowEdge, y: bandY, width: max(0, tapMaxX - style.rowEdge), height: bandH))
  }

  /// Two-track horizontal sliders glyph matching OpenCode Desktop's 15 pt
  /// `List options` icon (hollow knobs, round caps).
  private static let slidersImage: UIImage = {
    let size = CGSize(width: 15, height: 15)
    let renderer = UIGraphicsImageRenderer(size: size)
    return renderer.image { ctx in
      let cg = ctx.cgContext
      cg.setStrokeColor(UIColor.black.cgColor)
      cg.setLineWidth(1.25)
      cg.setLineCap(.round)
      let r: CGFloat = 1.9
      let left: CGFloat = 1.25
      let right: CGFloat = 13.75
      func track(y: CGFloat, knobX: CGFloat) {
        if knobX - r > left {
          cg.move(to: CGPoint(x: left, y: y))
          cg.addLine(to: CGPoint(x: knobX - r, y: y))
        }
        if knobX + r < right {
          cg.move(to: CGPoint(x: knobX + r, y: y))
          cg.addLine(to: CGPoint(x: right, y: y))
        }
        cg.addEllipse(in: CGRect(x: knobX - r, y: y - r, width: r * 2, height: r * 2))
      }
      track(y: 4.75, knobX: 9.75)
      track(y: 10.25, knobX: 5.25)
      cg.strokePath()
    }.withRenderingMode(.alwaysTemplate)
  }()

  private func placeStatus(centerX: CGFloat, midY: CGFloat, place: (UIView, CGRect) -> Void) {
    place(dot, CGRect(x: centerX - Self.dotDiameter / 2, y: midY - Self.dotDiameter / 2, width: Self.dotDiameter, height: Self.dotDiameter))
    place(ring, CGRect(x: centerX - 7, y: midY - 7, width: 14, height: 14))
  }

  func contextMenuInteraction(_ interaction: UIContextMenuInteraction, configurationForMenuAtLocation location: CGPoint) -> UIContextMenuConfiguration? {
    guard asHeader, let menu = actions.contextMenu(), !menu.children.isEmpty else { return nil }
    return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { _ in menu }
  }
}