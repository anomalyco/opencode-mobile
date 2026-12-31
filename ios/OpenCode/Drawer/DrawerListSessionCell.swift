import UIKit

/// What a session cell does, as closures: the cell never holds a store.
struct DrawerListRowActions {
  var select: () -> Void
  var pressed: () -> Void
  var menu: () -> UIMenu
  var beginDrag: (any UIDragSession, UIView?) -> Void
  var lifted: (String?) -> Void
  var togglePin: () -> Void
  var rename: () -> Void
  var toggleRead: () -> Void
  var unhide: (() -> Void)? = nil
  var hide: ((SidebarHideChoice?) -> Void)? = nil
  var archive: () -> Void
  var delete: () -> Void
  var movePinUp: () -> Void
  var movePinDown: () -> Void
}

/// A drawer session row, laid out by hand. The project tile, the fading
/// title, the status (a Core Animation ring or a dot), the selected
/// highlight and the time the reveal slides in all live in `slide`, which
/// the time reveal moves; the touch surface (`DrawerRowInteraction`'s row
/// view and coordinator: tap, hold menu, lift to pin or reorder) stays put
/// over the row, where `DrawerPinDrag` finds and moves this cell.
final class DrawerListSessionCell: UICollectionViewCell {
  private let slide = UIView()
  private let fill = UIView()
  private let outline = CAShapeLayer()
  private let bar = UIView()
  private let tile = DrawerListProjectTile()
  private let guideRail = UIView()
  private let title = DrawerListTitleView()
  private let subtitle = UILabel()
  private let trailingAge = UILabel()
  private let hiddenNote = UILabel()
  private let dot = UIView()
  private let ring = DrawerListActivityRing()
  private let time = UILabel()
  private let pinButton = UIButton(type: .system)
  private let readButton = UIButton(type: .system)
  private let hideButton = UIButton(type: .system)
  private let surface = DrawerRowInteraction.DrawerRowView()
  private var coordinator: DrawerRowInteraction.Coordinator?
  private let element = DrawerListRowAccessibilityView()
  /// The row as VoiceOver reads it.
  var accessibilityRow: UIView { element }
  /// The card-edge fade, on `contentView` so it stays
  /// put while `slide` moves through it: `edgeSlider` holds the opaque part
  /// and the ramp, and slides onto the edge; `edgeVeil` fades out above them
  /// as the fade gains strength.
  private let edgeMask = CALayer()
  private let edgeSlider = CALayer()
  private let edgeSolid = CALayer()
  private let edgeRamp = CAGradientLayer()
  private let edgeVeil = CALayer()
  private var revealOffset: CGFloat = 0

  private(set) var row: DrawerListRow?
  private var actions: DrawerListRowActions?
  /// The row's menu card stands in for it (`DrawerRowView.onHeld`).
  private var isHeld = false
  /// A drag's platter is a frozen copy the system drops without the
  /// raised surface going down: the row takes that surface over as the
  /// platter goes and fades it, so it never blinks off.
  private let landing = UIView()

  static let indicatorSize: CGFloat = 18

  override init(frame: CGRect) {
    super.init(frame: frame)
    guideRail.isUserInteractionEnabled = false
    guideRail.isHidden = true
    contentView.addSubview(guideRail)
    contentView.addSubview(slide)
    landing.layer.cornerCurve = .continuous
    landing.isUserInteractionEnabled = false
    landing.alpha = 0
    slide.addSubview(landing)
    fill.layer.cornerCurve = .continuous
    slide.addSubview(fill)
    outline.fillColor = nil
    outline.lineWidth = 1
    slide.layer.addSublayer(outline)
    bar.layer.cornerCurve = .continuous
    slide.addSubview(bar)
    slide.addSubview(tile)
    slide.addSubview(title)
    subtitle.numberOfLines = 1
    subtitle.lineBreakMode = .byTruncatingTail
    subtitle.isHidden = true
    slide.addSubview(subtitle)
    trailingAge.numberOfLines = 1
    trailingAge.textAlignment = .right
    trailingAge.isHidden = true
    slide.addSubview(trailingAge)
    hiddenNote.numberOfLines = 1
    hiddenNote.isHidden = true
    slide.addSubview(hiddenNote)
    dot.layer.cornerRadius = Self.dotDiameter / 2
    slide.addSubview(dot)
    slide.addSubview(ring)
    time.numberOfLines = 1
    time.textColor = .secondaryLabel
    time.textAlignment = .right
    time.alpha = 0
    slide.addSubview(time)
    slide.accessibilityElementsHidden = true
    surface.accessibilityElementsHidden = true
    // A cell always reports as a Cell; the row's own view reports as a
    // Button, so VoiceOver and UI tests read a row as one. `surface` fills
    // it and takes its touches, so a touch on the Button lands in the
    // Button's own view (the tap audit checks this).
    element.isAccessibilityElement = true
    element.addSubview(surface)
    contentView.addSubview(element)
    for button in [pinButton, readButton, hideButton] {
      button.tintColor = .secondaryLabel
      button.isHidden = true
      contentView.addSubview(button)
    }
    pinButton.addAction(UIAction { [weak self] _ in self?.actions?.togglePin() }, for: .touchUpInside)
    readButton.addAction(UIAction { [weak self] _ in self?.actions?.toggleRead() }, for: .touchUpInside)
    hideButton.addAction(UIAction { [weak self] _ in
      guard let self, let row = self.row else { return }
      switch row.inlineActions.hide {
      case let .choice(choice): self.actions?.hide?(choice)
      case .ask: self.actions?.hide?(nil)
      case .off: break
      }
    }, for: .touchUpInside)
    surface.onHeld = { [weak self] held in self?.setHeld(held) }
    isAccessibilityElement = false
    edgeSolid.backgroundColor = UIColor.black.cgColor
    edgeRamp.colors = [UIColor.black.cgColor, UIColor.clear.cgColor]
    edgeRamp.startPoint = CGPoint(x: 0, y: 0.5)
    edgeRamp.endPoint = CGPoint(x: 1, y: 0.5)
    edgeVeil.backgroundColor = UIColor.black.cgColor
    for layer in [edgeSolid, edgeRamp, edgeVeil] { edgeSlider.addSublayer(layer) }
    edgeMask.addSublayer(edgeSlider)
    registerForTraitChanges([UITraitPreferredContentSizeCategory.self, UITraitLegibilityWeight.self]) { (cell: Self, _) in
      guard let row = cell.row, let actions = cell.actions else { return }
      cell.configure(row, actions: actions, pinDrag: cell.coordinator?.row.pinDrag, iconClient: cell.tile.client)
    }
  }

  @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

  override func prepareForReuse() {
    super.prepareForReuse()
    coordinator?.releaseHeldIfNotDragging()
    setHeld(false)
    tile.prepareForReuse()
    tile.alpha = 1
    guideRail.isHidden = true
    ring.isSpinning = false
    landing.layer.removeAllAnimations()
    landing.alpha = 0
  }

  func configure(_ row: DrawerListRow, actions: DrawerListRowActions, pinDrag: DrawerPinDrag?, iconClient: ProjectIconClient, animated: Bool = true) {
    #if DEBUG
    if DrawerPerfProbe.isEnabled { DrawerPerfProbe.rowBodyEvaluations += 1 }
    #endif
    let previous = self.row
    // A row leaving this cell mid-hold or mid-drag ends it.
    if let previous, previous.session.id != row.session.id, let coordinator {
      coordinator.dismantle(surface)
    }
    self.row = row
    self.actions = actions
    tile.client = iconClient
    configureInteraction(row, actions: actions, pinDrag: pinDrag)

    let style = row.style
    let traits = traitCollection
    let emphasis = DrawerRowEmphasis(selected: row.selected, muted: row.muted, indicator: row.indicator)
    let weight = emphasis.weight(unread: style.unreadWeight, read: style.readWeight)
    let onTint = row.selected && style.row.selection == .tint
    let color: UIColor = if onTint {
      .white
    } else if row.hidden {
      row.increasedContrast ? .secondaryLabel : .secondaryLabel.withAlphaComponent(0.68)
    } else if row.muted {
      .secondaryLabel
    } else if emphasis == .active, style.unreadTone != .primary {
      style.unreadTone.uiColor
    } else {
      UIColor.label.withAlphaComponent(emphasis.opacity(increasedContrast: row.increasedContrast, readOpacity: style.readOpacity))
    }
    title.configure(
      text: row.session.title,
      font: DrawerListFonts.font(style.row.rowFont.uiTextStyle, weight: weight, traits: traits),
      color: color,
      fade: style.row.titleFade,
      time: row.time,
      reducedMotion: row.reducedMotion
    )

    if let project = row.project {
      tile.isHidden = false
      tile.reducedMotion = row.reducedMotion
      tile.increasedContrast = row.increasedContrast
      let side = DrawerListProjectTile.side(base: style.row.projectIconSize, category: traits.preferredContentSizeCategory)
      tile.configure(project: project, server: row.server, muted: row.muted || row.hidden, side: side, style: style.row.projectTile)
      tile.alpha = row.hidden ? 0.45 : 1
    } else {
      tile.isHidden = true
    }

    time.font = DrawerListFonts.monospacedDigits(DrawerListFonts.font(.footnote, weight: .regular, traits: traits))
    time.text = row.time
    configureMetadata(row, traits: traits)

    // The selected row's mark: the shipped fill, the accent behind it, an
    // outline, or a bar at its leading edge.
    let selection = row.selected ? style.row.selection : nil
    fill.layer.cornerRadius = style.cornerRadius
    fill.backgroundColor = switch selection {
    case .fill: UIColor.label.withAlphaComponent(style.row.selectionOpacity)
    case .tint: tintColor
    default: .clear
    }
    outline.isHidden = selection != .outline
    outline.strokeColor = UIColor.label.withAlphaComponent(min(style.row.selectionOpacity * 2.5, 1)).resolvedColor(with: traits).cgColor
    bar.isHidden = selection != .bar
    bar.backgroundColor = tintColor

    applyIndicator(row, animated: animated && previous?.session.id == row.session.id && previous?.indicator != row.indicator)
    if previous?.session.id != row.session.id { isHeld = false }
    applyHidden()

    element.accessibilityIdentifier = "drawer-session-row-\(row.session.id)"
    element.accessibilityLabel = row.session.title
    element.accessibilityValue = row.accessibilityValue
    element.accessibilityTraits = row.selected ? [.button, .selected] : .button
    var custom = [
      UIAccessibilityCustomAction(name: (row.isPinned || row.isPinnedSection) ? "Unpin" : "Pin") { _ in actions.togglePin(); return true },
      UIAccessibilityCustomAction(name: "Rename") { _ in actions.rename(); return true },
      UIAccessibilityCustomAction(name: row.unread ? "Mark as Read" : "Mark as Unread") { _ in actions.toggleRead(); return true },
    ]
    if row.hidden, let unhide = actions.unhide {
      custom.append(UIAccessibilityCustomAction(name: "Unhide") { _ in unhide(); return true })
    } else if row.canHide, let hide = actions.hide {
      custom.append(UIAccessibilityCustomAction(name: "Hide") { _ in hide(nil); return true })
    }
    custom.append(UIAccessibilityCustomAction(name: "Delete") { _ in actions.delete(); return true })
    if row.isPinnedSection {
      custom.append(UIAccessibilityCustomAction(name: "Move Up") { _ in actions.movePinUp(); return true })
      custom.append(UIAccessibilityCustomAction(name: "Move Down") { _ in actions.movePinDown(); return true })
    }
    element.accessibilityCustomActions = custom
    element.activate = actions.select

    let reflow = previous.map { $0.indicator == .none } != (row.indicator == .none) && previous?.session.id == row.session.id
    setNeedsLayout()
    // The title makes room for the status on the indicator's own spring.
    if animated, reflow, window != nil, !row.reducedMotion {
      Motion.microIn.animate(reduceMotion: false) { self.layoutIfNeeded() }
    }
  }

  private func setHeld(_ held: Bool) {
    guard held != isHeld else { return }
    isHeld = held
    applyHidden()
  }

  /// The menu's card or a drag's platter stands in for the row while it's
  /// held or lifted; only one copy is ever on screen.
  private func applyHidden() {
    // At once, even inside UIKit's lift animation: a fading copy would trail
    // the drawer's lifted row (`DrawerLiftedRow`).
    UIView.performWithoutAnimation {
      let alpha: CGFloat = isHeld || row?.isLifted == true ? 0 : 1
      slide.alpha = alpha
      pinButton.alpha = alpha
      readButton.alpha = alpha
      hideButton.alpha = alpha
    }
  }

  /// A drop has landed here (`DrawerPinDrag.completeDrop`). The commit runs
  /// without animations, so the fade starts on the next turn, by when the
  /// platter has gone.
  func land() {
    landing.layer.removeAllAnimations()
    guard window != nil, DrawerTunables.holdStyle.value != .flat else {
      landing.alpha = 0
      return
    }
    landing.backgroundColor = UIColor { $0.userInterfaceStyle == .dark ? .secondarySystemBackground : .systemBackground }
    landing.alpha = 1
    DispatchQueue.main.async { [weak self] in
      guard let self, self.landing.alpha > 0 else { return }
      // The raised surface leaves on `swap`'s exit as the row shows.
      Motion.swap.animate(.exit, reduceMotion: false) {
        self.landing.alpha = 0
      }
    }
  }

  private func configureInteraction(_ row: DrawerListRow, actions: DrawerListRowActions, pinDrag: DrawerPinDrag?) {
    let interaction = DrawerRowInteraction(
      sessionID: row.session.id,
      pinDrag: pinDrag,
      select: actions.select,
      pressed: actions.pressed,
      menu: actions.menu,
      beginDrag: actions.beginDrag,
      windowTarget: row.style.row.opensWindows
        ? SessionWindowTarget(serverID: row.server.persistenceID, sessionID: row.session.id) : nil,
      lifted: actions.lifted,
      reducedMotion: row.reducedMotion
    )
    surface.sessionID = row.session.id
    if let coordinator {
      coordinator.row = interaction
      return
    }
    let coordinator = DrawerRowInteraction.Coordinator(row: interaction)
    self.coordinator = coordinator
    DrawerRowInteraction.install(on: surface, coordinator: coordinator)
  }

  private func applyIndicator(_ row: DrawerListRow, animated: Bool) {
    let showsDot = row.indicator == .attention || row.indicator == .failed || row.indicator == .unread
    let change = {
      self.ring.alpha = row.indicator == .running ? 1 : 0
      self.dot.alpha = showsDot ? 1 : 0
    }
    ring.isSpinning = row.indicator == .running && !row.reducedMotion
    ring.opaqueTail = UIAccessibility.isReduceTransparencyEnabled || row.increasedContrast
    // Restrained monochrome palette: amber strictly for attention, red
    // strictly for failure, neutral primary ink for unread, and the same
    // secondary-label ring for both pinned and running rows.
    switch row.indicator {
    case .attention:
      dot.backgroundColor = .systemOrange
    case .failed:
      dot.backgroundColor = .systemRed
    case .unread:
      dot.backgroundColor = UIColor.label.withAlphaComponent(row.increasedContrast ? 1 : 0.82)
    case .running, .none:
      break
    }
    // The dot and the ring arrive on `Motion.microIn` and leave on
    // `microOut`, cross-fading (`Motion.reduced`) under Reduce Motion.
    if animated, window != nil {
      Motion.microIn.animate(row.indicator == .none ? .exit : .enter, reduceMotion: row.reducedMotion, animations: change)
    } else {
      change()
    }
  }

  private func configureMetadata(_ row: DrawerListRow, traits: UITraitCollection) {
    guideRail.backgroundColor = UIColor.label.withAlphaComponent(row.increasedContrast ? 0.24 : 0.13)
    let metaFont = DrawerListFonts.font(.caption1, weight: .regular, traits: traits)
    subtitle.font = metaFont
    hiddenNote.font = metaFont
    trailingAge.font = DrawerListFonts.monospacedDigits(metaFont)

    if row.subtitleServer != nil || row.subtitleProject != nil {
      subtitle.isHidden = false
      let text = NSMutableAttributedString()
      let ink: UIColor = row.increasedContrast ? .secondaryLabel : .secondaryLabel.withAlphaComponent(0.85)
      if let server = row.subtitleServer {
        text.append(NSAttributedString(string: server, attributes: [.font: metaFont, .foregroundColor: ink]))
      }
      if let project = row.subtitleProject {
        if row.subtitleServer != nil {
          text.append(NSAttributedString(string: " / ", attributes: [.font: metaFont, .foregroundColor: UIColor.tertiaryLabel]))
        }
        text.append(NSAttributedString(string: project, attributes: [.font: metaFont, .foregroundColor: ink]))
      }
      subtitle.attributedText = text
    } else {
      subtitle.isHidden = true
      subtitle.attributedText = nil
    }

    let hasSubtitle = !subtitle.isHidden
    let showsAge = row.showsTime && !row.age.isEmpty && (hasSubtitle || (row.indicator == .none && !row.muted))
    trailingAge.isHidden = !showsAge
    trailingAge.text = showsAge ? row.age : nil
    trailingAge.textColor = row.increasedContrast ? .secondaryLabel : .secondaryLabel.withAlphaComponent(0.72)

    if let note = row.hiddenNote {
      hiddenNote.isHidden = false
      hiddenNote.text = note
      hiddenNote.textColor = row.increasedContrast ? .secondaryLabel : .tertiaryLabel
    } else {
      hiddenNote.isHidden = true
      hiddenNote.text = nil
    }

    let iconCfg = UIImage.SymbolConfiguration(pointSize: 12.5, weight: .regular)
    pinButton.isHidden = !row.inlineActions.pin
    if !pinButton.isHidden {
      let pinned = row.isPinned || row.isPinnedSection
      pinButton.setImage(UIImage(systemName: pinned ? "pin.slash" : "pin", withConfiguration: iconCfg), for: .normal)
      pinButton.accessibilityLabel = pinned ? "Unpin" : "Pin"
    }
    readButton.isHidden = !row.inlineActions.markRead
    if !readButton.isHidden {
      readButton.setImage(UIImage(systemName: row.unread ? "envelope.open" : "envelope.badge", withConfiguration: iconCfg), for: .normal)
      readButton.accessibilityLabel = row.unread ? "Mark as Read" : "Mark as Unread"
    }
    hideButton.isHidden = !row.inlineActions.hide.isEnabled
    if !hideButton.isHidden {
      hideButton.setImage(UIImage(systemName: "eye.slash", withConfiguration: iconCfg), for: .normal)
      hideButton.accessibilityLabel = "Hide"
    }
  }

  /// The time reveal: the row slides toward the card, its time riding in on
  /// the leading side. Under Reduce Motion the row
  /// stays put and the title cross-fades into the time.
  func applyReveal(offset: CGFloat, progress: CGFloat) {
    let reduced = row?.reducedMotion ?? false
    let shift = reduced || offset == 0 ? CGAffineTransform.identity : CGAffineTransform(translationX: offset, y: 0)
    slide.transform = shift
    pinButton.transform = shift
    readButton.transform = shift
    hideButton.transform = shift
    time.alpha = reduced ? 0 : progress
    title.applyReveal(progress: progress)
    revealOffset = reduced ? 0 : offset
    updateEdgeMask()
  }

  /// The whole row (icon, title, status, selected fill) fades out over the
  /// last `titleFade` points before its resting trailing edge, the card's,
  /// instead of being cut off there. The slide is a plain translation, so the card is on the right in either
  /// layout direction. The mask goes on with the first point of slide and
  /// off when the row is back at exactly zero (the release spring's settle);
  /// a new mask starts at no strength and eases in on `Motion.swap`, and
  /// its ramp starts `titleFade` past the edge and slides onto it over the
  /// first `revealFadeRamp` points. Per frame only the slider's position
  /// changes.
  private func updateEdgeMask() {
    guard let row, revealOffset != 0 else {
      if contentView.layer.mask != nil { contentView.layer.mask = nil }
      return
    }
    let style = row.style
    let fade = max(style.row.titleFade, 0.5)
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    let shift = fade * min(max(revealOffset, 0) / max(style.row.revealFadeRamp, 1), 1)
    edgeSlider.transform = CATransform3DMakeTranslation(-shift, 0, 0)
    if contentView.layer.mask !== edgeMask {
      layoutEdgeMask()
      contentView.layer.mask = edgeMask
      edgeVeil.opacity = 0
      edgeVeil.add(Motion.swap.caFade(from: 1, to: 0, reduceMotion: false), forKey: "strength")
    }
    CATransaction.commit()
  }

  /// Fixed in the cell: from `DrawerTimeReveal.fadeGutter` before the row (so
  /// the revealed time shows) to `titleFade` past its trailing edge.
  private func layoutEdgeMask() {
    guard let row else { return }
    let style = row.style
    let fade = max(style.row.titleFade, 0.5)
    let bounds = contentView.bounds
    let rowMaxX = bounds.width - style.rowEdge
    let minX = -DrawerTimeReveal.fadeGutter
    let width = rowMaxX + fade - minX
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    edgeMask.frame = CGRect(x: minX, y: 0, width: width, height: bounds.height)
    // Bounds and position, not frame: the slider is translated mid-reveal,
    // and setting its frame would fold that translation into its position.
    edgeSlider.bounds = edgeMask.bounds
    edgeSlider.position = CGPoint(x: edgeMask.bounds.midX, y: edgeMask.bounds.midY)
    edgeSolid.frame = CGRect(x: 0, y: 0, width: width - fade, height: bounds.height)
    edgeRamp.frame = CGRect(x: width - fade, y: 0, width: fade, height: bounds.height)
    edgeVeil.frame = edgeMask.bounds
    CATransaction.commit()
  }

  // MARK: Layout

  static let twoLineMinHeight: CGFloat = 54
  static let lineGap: CGFloat = 2
  static let verticalPadding: CGFloat = 7
  static let dotDiameter: CGFloat = 8
  static let inlineButtonWidth: CGFloat = 44

  /// The row's height at this width: 1-line, 2-line (when Project or Server is
  /// shown), plus an optional `Hidden until reply` line, scaling with Dynamic Type.
  static func height(for row: DrawerListRow, traits: UITraitCollection) -> CGFloat {
    let style = row.style
    let regular = DrawerListFonts.font(style.row.rowFont.uiTextStyle, weight: .regular, traits: traits)
    let semibold = DrawerListFonts.font(style.row.rowFont.uiTextStyle, weight: .semibold, traits: traits)
    var line = ceil(max(regular.lineHeight, semibold.lineHeight))
    if row.project != nil {
      line = max(line, DrawerListProjectTile.side(base: style.row.projectIconSize, category: traits.preferredContentSizeCategory))
    }
    let hasSubtitle = row.subtitleServer != nil || row.subtitleProject != nil
    let hasHiddenNote = row.hiddenNote != nil
    let metaLine = ceil(DrawerListFonts.font(.caption1, weight: .regular, traits: traits).lineHeight)
    var content = line
    var minimum = style.rowHeight
    if hasSubtitle {
      content += lineGap + metaLine
      minimum = max(minimum, twoLineMinHeight)
    }
    if hasHiddenNote {
      content += lineGap + metaLine
      minimum = max(minimum, hasSubtitle ? 70 : twoLineMinHeight)
    }
    let padded = (hasSubtitle || hasHiddenNote) ? content + verticalPadding * 2 : content
    return max(minimum, padded) + style.row.rowGap
  }

  override func preferredLayoutAttributesFitting(_ attributes: UICollectionViewLayoutAttributes) -> UICollectionViewLayoutAttributes {
    guard let row else { return attributes }
    let fitted = attributes.copy() as! UICollectionViewLayoutAttributes
    fitted.size.height = Self.height(for: row, traits: traitCollection)
    return fitted
  }

  override func layoutSubviews() {
    super.layoutSubviews()
    guard let row else { return }
    if contentView.layer.mask === edgeMask { layoutEdgeMask() }
    let style = row.style
    let bounds = contentView.bounds
    let rtl = effectiveUserInterfaceLayoutDirection == .rightToLeft
    let tileSide = DrawerListProjectTile.side(base: style.row.projectIconSize, category: traitCollection.preferredContentSizeCategory)
    // Align indented project-group rows with the project header's title edge.
    let indent: CGFloat = row.underProject ? (tileSide + style.row.projectIconGap) : 0

    // Subtle 1 pt vertical guide rail centered under the project header's icon.
    if row.rail != .none {
      guideRail.isHidden = false
      let scale = max(traitCollection.displayScale, 1)
      let railW = max(1, (1 * scale).rounded() / scale)
      let railCenter = style.rowEdge + style.textInset + tileSide / 2
      let railX = ((railCenter - railW / 2) * scale).rounded() / scale
      let top: CGFloat = (row.rail == .first || row.rail == .single) ? 4 : 0
      let bottom: CGFloat = (row.rail == .last || row.rail == .single) ? 5 : 0
      let frame = CGRect(x: railX, y: top, width: railW, height: max(0, bounds.height - top - bottom))
      guideRail.frame = rtl ? CGRect(x: bounds.width - frame.maxX, y: frame.minY, width: frame.width, height: frame.height) : frame
    } else {
      guideRail.isHidden = true
    }

    let rowX = rtl ? style.rowEdge : style.rowEdge + indent
    let rowFrame = CGRect(
      x: rowX, y: style.row.rowGap / 2,
      width: max(0, bounds.width - style.rowEdge * 2 - indent),
      height: max(0, bounds.height - style.row.rowGap)
    )
    // `slide` moves with the reveal by transform only; never re-frame it
    // under a transform.
    let transform = slide.transform
    slide.transform = .identity
    slide.frame = rowFrame
    slide.transform = transform

    let width = rowFrame.width
    let height = rowFrame.height
    func place(_ view: UIView, _ frame: CGRect) {
      view.frame = rtl ? CGRect(x: width - frame.maxX, y: frame.minY, width: frame.width, height: frame.height) : frame
    }
    fill.frame = CGRect(origin: .zero, size: rowFrame.size)
    landing.frame = fill.frame
    landing.layer.cornerRadius = DrawerMetrics.rowCornerRadius
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    outline.frame = fill.frame
    outline.path = UIBezierPath(roundedRect: fill.frame.insetBy(dx: 0.5, dy: 0.5), cornerRadius: max(style.cornerRadius - 0.5, 0)).cgPath
    CATransaction.commit()
    place(bar, CGRect(x: 0, y: 10, width: 3, height: max(0, height - 20)))
    bar.layer.cornerRadius = 1.5

    let hasSubtitle = !subtitle.isHidden
    let hasHiddenNote = !hiddenNote.isHidden
    let lineHeight = max(title.lineHeight, tile.isHidden ? 0 : tile.side)
    let metaH = ceil(subtitle.font.lineHeight)
    let noteH = ceil(hiddenNote.font.lineHeight)
    var stackH = lineHeight
    if hasSubtitle { stackH += Self.lineGap + metaH }
    if hasHiddenNote { stackH += Self.lineGap + noteH }
    let stackTop = (height - stackH) / 2
    let lineMidY = stackTop + lineHeight / 2

    var x = style.textInset
    if !tile.isHidden {
      place(tile, CGRect(x: x, y: lineMidY - tile.side / 2, width: tile.side, height: tile.side))
      x += tile.side + style.row.projectIconGap
    }

    let indicator = Self.indicatorSize
    let indicatorX = width - style.trailingInset - indicator
    let indicatorCenterX = indicatorX + indicator / 2
    let showsInlineAge = !hasSubtitle && !trailingAge.isHidden
    var rightEdge = width - style.trailingInset
    if row.indicator != .none {
      rightEdge = indicatorX - style.row.statusGap
    } else if showsInlineAge {
      let ageW = ceil(trailingAge.sizeThatFits(CGSize(width: 80, height: lineHeight)).width)
      let ageX = width - style.trailingInset - ageW
      place(trailingAge, CGRect(x: ageX, y: lineMidY - metaH / 2, width: ageW, height: metaH))
      rightEdge = ageX - max(style.row.statusGap, 6)
    }

    // Each inline quick action gets a full non-overlapping 44x44 pt hit target;
    // keep at least 100 pt for the title and drop trailing extras to the hold
    // menu when the drawer is too narrow.
    let enabledButtons = [pinButton, readButton, hideButton].filter { !$0.isHidden }
    let maxFitting = max(0, Int(floor((rightEdge - x - 100) / Self.inlineButtonWidth)))
    let visibleButtons = Array(enabledButtons.prefix(maxFitting))
    for overflow in enabledButtons.dropFirst(maxFitting) { overflow.frame = .zero }
    if !visibleButtons.isEmpty {
      let actionsWidth = CGFloat(visibleButtons.count) * Self.inlineButtonWidth
      let startX = rightEdge - actionsWidth
      let btnH = max(44, min(height, 44))
      let btnY = hasSubtitle ? max(0, min(height - btnH, lineMidY - btnH / 2)) : (height - btnH) / 2
      for (idx, btn) in visibleButtons.enumerated() {
        let bx = startX + CGFloat(idx) * Self.inlineButtonWidth
        let inRow = CGRect(x: bx, y: btnY, width: Self.inlineButtonWidth, height: btnH)
        let resolved = rtl ? CGRect(x: width - inRow.maxX, y: inRow.minY, width: inRow.width, height: inRow.height) : inRow
        let saved = btn.transform
        btn.transform = .identity
        btn.frame = resolved.offsetBy(dx: rowFrame.minX, dy: rowFrame.minY)
        btn.transform = saved
      }
      rightEdge = startX - 4
    }
    accessibilityElements = visibleButtons.isEmpty ? [element] : ([element] + visibleButtons)

    element.frame = rowFrame
    surface.frame = element.bounds

    place(title, CGRect(x: x, y: lineMidY - lineHeight / 2, width: max(0, rightEdge - x), height: lineHeight))
    place(ring, CGRect(x: indicatorCenterX - 7, y: lineMidY - 7, width: 14, height: 14))
    place(dot, CGRect(x: indicatorCenterX - Self.dotDiameter / 2, y: lineMidY - Self.dotDiameter / 2, width: Self.dotDiameter, height: Self.dotDiameter))

    var nextY = stackTop + lineHeight + Self.lineGap
    if hasSubtitle {
      var subMaxX = width - style.trailingInset
      if !trailingAge.isHidden {
        let ageW = ceil(trailingAge.sizeThatFits(CGSize(width: 80, height: metaH)).width)
        let ageX = subMaxX - ageW
        place(trailingAge, CGRect(x: ageX, y: nextY, width: ageW, height: metaH))
        subMaxX = ageX - 8
      }
      place(subtitle, CGRect(x: x, y: nextY, width: max(0, subMaxX - x), height: metaH))
      subtitle.textAlignment = rtl ? .right : .left
      nextY += metaH + Self.lineGap
    }
    if hasHiddenNote {
      place(hiddenNote, CGRect(x: x, y: nextY, width: max(0, width - style.trailingInset - x), height: noteH))
      hiddenNote.textAlignment = rtl ? .right : .left
    }

    // Right-aligned in the gutter the slide opens, `spacing` before the row.
    let timeSize = time.sizeThatFits(CGSize(width: CGFloat.greatestFiniteMagnitude, height: height))
    place(time, CGRect(x: -DrawerTimeReveal.spacing - timeSize.width, y: (height - timeSize.height) / 2, width: timeSize.width, height: timeSize.height))
  }
}

/// The session row as VoiceOver and UI tests see it: one Button over the
/// row, with its state as the value and the menu's actions as custom actions.
final class DrawerListRowAccessibilityView: UIView {
  var activate: (() -> Void)?

  override func accessibilityActivate() -> Bool {
    activate?()
    return activate != nil
  }
}
