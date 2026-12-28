import Sharing
import SwiftUI

// MARK: - One frame for every inline picture

/// A lone picture at its own shape, leading, and no taller than `maxHeight`:
/// its frame is the picture's, with nothing beside or behind it. Shapes past
/// `JustifiedImageRows.aspects` fill a frame at that edge, cropped.
struct InlineImageFrame: Layout {
  let aspect: CGFloat
  var maxHeight = MediaFrame.inlineImageMaxHeight

  func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
    MediaFrame.fittedImageSize(aspect: aspect, columnWidth: max(0, proposal.width ?? 360), maxHeight: maxHeight)
  }

  func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
    for view in subviews { view.place(at: bounds.origin, proposal: ProposedViewSize(bounds.size)) }
  }
}

/// Media one under another. One that shows nothing yet, or no longer, stays
/// mounted at no height and leaves no gap.
struct MediaStack: Layout {
  var spacing: CGFloat

  private nonisolated func arrange(_ subviews: Subviews, width: CGFloat?) -> (tops: [CGFloat], size: CGSize) {
    var tops: [CGFloat] = [], size = CGSize.zero
    for subview in subviews {
      let own = subview.sizeThatFits(.init(width: width, height: nil))
      if own.height >= 0.5, size.height > 0 { size.height += spacing }
      tops.append(size.height)
      size.height += own.height
      size.width = max(size.width, own.width)
    }
    return (tops, size)
  }

  func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
    arrange(subviews, width: proposal.width).size
  }

  func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
    for (subview, top) in zip(subviews, arrange(subviews, width: proposal.width).tops) {
      subview.place(at: CGPoint(x: bounds.minX, y: bounds.minY + top), proposal: .init(width: proposal.width, height: nil))
    }
  }
}

/// What lies behind a picture: seen through a transparent one, and while its
/// pixels load. Dark ink on nothing would vanish on a dark page, so there it
/// gets the light surface it was drawn for.
struct InlineImageBacking: View {
  var hasDarkInk = false
  @Environment(\.colorScheme) private var colorScheme

  var body: some View {
    if hasDarkInk {
      colorScheme == .dark ? Color(white: 0.96) : Color(.systemBackground)
    } else {
      Color(.secondarySystemBackground)
    }
  }
}

extension View {
  /// The edge every inline picture has: its corners, and the hairline that
  /// holds a pale one off a pale page.
  func inlineImageEdge(_ shape: some InsettableShape) -> some View {
    clipShape(shape)
      .overlay {
        shape.strokeBorder(MediaFrame.hairline, lineWidth: MediaFrame.hairlineWidth).allowsHitTesting(false)
      }
  }

  /// The menu every inline picture has, which lifts it by its own `outline`.
  /// `file` is where it was read from;
  /// `source` names the original when it isn't a file (a web address, a
  /// `data:` or `media:` URL), so saving can start from that.
  func inlineImageMenu(
    outline: some Shape, image: UIImage?, name: String, file: AgentFileReference? = nil, source: String? = nil,
    open: @escaping () -> Void
  ) -> some View {
    contentShape(.contextMenuPreview, outline)
      .modifier(InlineImageMenu(image: image, name: name, file: file, source: source, open: open))
  }
}

private struct InlineImageMenu: ViewModifier {
  let image: UIImage?
  let name: String
  let file: AgentFileReference?
  let source: String?
  let open: () -> Void
  @Environment(\.inlineMediaActions) private var actions

  func body(content: Content) -> some View {
    content.contextMenu {
      Button("Open", systemImage: "arrow.up.left.and.arrow.down.right", action: open)
      if let image {
        Divider()
        Button("Copy Image", systemImage: "doc.on.doc") { actions.copyImage(image) }
        Button("Save to Photos", systemImage: "square.and.arrow.down") { actions.saveImage(image, file, source) }
        Button("Share…", systemImage: "square.and.arrow.up") { actions.shareImage(image, name, file) }
      }
      if let file, file.movieBlob == nil {
        Divider()
        Button("Copy Path", systemImage: "link") { actions.copyText(file.path) }
      }
    }
  }
}

nonisolated extension CACornerMask {
  /// A tile's outline in a group of pictures: a card's corner where it's on
  /// the group's own corner, a small one where it meets another tile.
  func tileShape(outer: CGFloat, inner: CGFloat) -> UnevenRoundedRectangle {
    UnevenRoundedRectangle(
      topLeadingRadius: contains(.layerMinXMinYCorner) ? outer : inner,
      bottomLeadingRadius: contains(.layerMinXMaxYCorner) ? outer : inner,
      bottomTrailingRadius: contains(.layerMaxXMaxYCorner) ? outer : inner,
      topTrailingRadius: contains(.layerMaxXMinYCorner) ? outer : inner,
      style: .continuous
    )
  }
}

/// The number of pictures past the last tile shown, over it.
struct ImageOverflowCount: View {
  let count: Int

  var body: some View {
    ZStack {
      Color.black.opacity(0.42)
      Text("+\(count)")
        .font(.title3.weight(.semibold))
        .monospacedDigit()
        .lineLimit(1)
        .minimumScaleFactor(0.75)
        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
        .foregroundStyle(.white)
        .padding(.horizontal, 8)
    }
    .allowsHitTesting(false)
    .accessibilityHidden(true)
  }
}

/// A picture's place in its row, to say how much its height is about to
/// change by. Held in `@State`, never observed.
final class InlineImageRow {
  let anchor = AgentImageRowAnchor()
  /// The column it's in, once laid out.
  var width: CGFloat = 0
  /// What it shows now: a cell used again takes its row to another.
  weak var owner: AnyObject?
  nonisolated deinit {}  // swiftlang/swift#88036; see ConnectionMonitor
}

// MARK: - Tool images

/// Images a tool read, whole and in order, so they can be read without
/// opening them: justified rows (`JustifiedImageRows`) where each row's images
/// share a height and together fill the width, up to `maxVisibleTiles` inline
/// (larger sets show a `+N` badge on the final visible tile). Never decodes
/// images synchronously in `body`; tapping any tile opens every image in the
/// native gallery. Images the server no longer has aren't shown.
struct ToolImageMosaic: View {
  /// Maximum number of tiles rendered inline in one mosaic cell.
  nonisolated static let maxVisibleTiles = 12

  let images: [OpenCodeImageAttachment]
  let onPreview: (String) -> Void
  /// Shapes of tiles as they loaded or were first shown. The server sends no
  /// dimensions for `media:` tool images, so without these they'd be square
  /// until loaded, and again after a memory warning empties the caches.
  @State private var loadedAspects: [String: CGFloat] = [:]
  /// The row's place in the transcript, to say its height is about to change.
  @State private var row = InlineImageRow()
  /// Images found gone while they loaded.
  @State private var missing: Set<String> = []
  @Environment(\.transcriptDragContext) private var dragContext
  @Shared(.experimental(.mediaCarousel)) private var mediaCarouselExperiment

  /// The images the server still has, as far as anyone has asked.
  nonisolated static func available(_ images: [OpenCodeImageAttachment], server: OpenCodeServer?) -> [OpenCodeImageAttachment] {
    images.filter { !MediaReferenceResolver.isUnavailable($0, server: server) }
  }

  var body: some View {
    let images = Self.available(images, server: dragContext.server).filter { !missing.contains($0.id) }
    if images.isEmpty {
      Color.clear.frame(height: 0).accessibilityHidden(true)
    } else {
      mosaic(images)
    }
  }

  @ViewBuilder
  private func mosaic(_ images: [OpenCodeImageAttachment]) -> some View {
    let usesCarousel = ExperimentalFeature.mediaCarousel.isActive(mediaCarouselExperiment) && images.count >= 2
    if usesCarousel {
      let carouselLongEdge = MediaCarouselLayout.cardThumbnailLongEdge
      let stripID = images.first?.id ?? "tool-carousel"
      MediaCarouselStrip(
        stripID: stripID,
        items: images,
        aspect: { _, attachment in
          let size = MediaReferenceResolver.headerPixelSize(for: attachment)
            ?? MediaReferenceResolver.cachedThumbnail(for: attachment, maxLongEdge: carouselLongEdge)?.size
          return Self.aspect(for: attachment, decoded: size, loaded: loadedAspects)
        }
      ) { index, attachment, _, cornerRadius in
        let cached = MediaReferenceResolver.cachedThumbnail(for: attachment, maxLongEdge: carouselLongEdge)
        let size = MediaReferenceResolver.headerPixelSize(for: attachment) ?? cached?.size
        let cardAspect = Self.aspect(for: attachment, decoded: size, loaded: loadedAspects)
        ToolImageMosaicTile(
          attachment: attachment,
          initialImage: cached,
          index: index,
          total: images.count,
          maxLongEdge: carouselLongEdge,
          cornerRadius: cornerRadius,
          onPreview: onPreview,
          onLoad: { size in loaded(size, for: attachment.id, laidOutAt: cardAspect) },
          onMissing: { gone(attachment.id) }
        )
      }
      .accessibilityElement(children: .contain)
      .accessibilityIdentifier("tool-image-carousel")
    } else {
      let maxLongEdge = Self.thumbnailLongEdge(forImageCount: images.count)
      let visibleCount = Self.visibleCount(for: images.count)
      let overflowCount = Self.overflowCount(for: images.count)
      let visibleImages = Array(images.prefix(visibleCount))
      let cached = visibleImages.map { MediaReferenceResolver.cachedThumbnail(for: $0, maxLongEdge: maxLongEdge) }
      let sizes: [CGSize?] = zip(visibleImages, cached).map { attachment, image in
        MediaReferenceResolver.headerPixelSize(for: attachment) ?? image?.size
      }
      let aspects = Self.aspects(visibleImages, decoded: sizes, loaded: loadedAspects)
      let corners = JustifiedImageRows.corners(aspects: aspects)
      JustifiedImagesLayout(aspects: aspects) {
        ForEach(Array(visibleImages.enumerated()), id: \.element.id) { index, attachment in
          let isOverflowTile = overflowCount > 0 && index == visibleCount - 1
          ToolImageMosaicTile(
            attachment: attachment,
            initialImage: cached[index],
            index: index,
            total: images.count,
            maxLongEdge: maxLongEdge,
            overflowCount: isOverflowTile ? overflowCount : 0,
            mediaIDs: isOverflowTile ? images[index...].map(\.id) : [attachment.id],
            corners: corners[index],
            onPreview: onPreview,
            onLoad: { size in loaded(size, for: attachment.id, laidOutAt: aspects[index], among: aspects, at: index) },
            onMissing: { gone(attachment.id) }
          )
        }
      }
      .clipped()
      .background { AgentImageRowAnchor.Placement(anchor: row.anchor) }
      .onGeometryChange(for: CGFloat.self, of: { $0.size.width }) { row.width = $0 }
      .accessibilityElement(children: .contain)
      .accessibilityIdentifier("tool-image-mosaic")
    }
  }

  /// Thumbnail long-edge decode bound for a mosaic of `count` total images:
  /// a lone image stays at `thumbnailLongEdge` (1,600 px) while multi-image
  /// grids use `mosaicThumbnailLongEdge` (640 px).
  nonisolated static func thumbnailLongEdge(forImageCount count: Int) -> Int {
    count > 1 ? ImageDownsampling.mosaicThumbnailLongEdge : ImageDownsampling.thumbnailLongEdge
  }

  /// Number of tiles laid out inline for a mosaic containing `total` images.
  nonisolated static func visibleCount(for total: Int, limit: Int = maxVisibleTiles) -> Int {
    guard total > 0, limit > 0 else { return 0 }
    return min(total, limit)
  }

  /// Number of images hidden behind the `+N` overlay on the final visible tile
  /// (`0` when `total <= limit`).
  nonisolated static func overflowCount(for total: Int, limit: Int = maxVisibleTiles) -> Int {
    max(0, total - visibleCount(for: total, limit: limit))
  }

  nonisolated static func aspect(
    for attachment: OpenCodeImageAttachment,
    decoded size: CGSize?,
    loaded: [String: CGFloat]
  ) -> CGFloat {
    if let size, size.width > 0, size.height > 0 { return size.width / size.height }
    return loaded[attachment.id] ?? attachment.aspectRatio ?? 1
  }

  /// Each tile's shape: its decoded image, else the size it loaded at, else
  /// the server's dimensions, else square.
  nonisolated static func aspects(_ images: [OpenCodeImageAttachment], decoded: [CGSize?], loaded: [String: CGFloat]) -> [CGFloat] {
    zip(images, decoded).map { attachment, size in
      aspect(for: attachment, decoded: size, loaded: loaded)
    }
  }

  /// What a tile's image of `size` changes: the shape to remember (nil when
  /// already known), and whether the row's height may change, as it does
  /// when a new shape differs from the one the tile was laid out at. A known
  /// shape is already in the layout, whatever `laidOutAt` was captured.
  nonisolated static func change(
    for size: CGSize, known: CGFloat?, laidOutAt: CGFloat
  ) -> (record: CGFloat?, revisesRow: Bool) {
    guard size.width > 0, size.height > 0 else { return (nil, false) }
    let aspect = size.width / size.height
    let isKnown = known.map { abs($0 - aspect) < 0.001 } ?? false
    if isKnown { return (nil, false) }
    return (aspect, abs(laidOutAt - aspect) >= 0.001)
  }

  /// A new shape marks the row revised first (`imageContentRevised`), so the
  /// list eases it, or lands it with the offset compensated above the
  /// reader, and takes the height through the cell's self-sizing, never a
  /// SwiftUI height animation as well.
  /// The carousel's height never changes, so it passes no `aspects`.
  private func loaded(_ size: CGSize, for id: String, laidOutAt: CGFloat, among aspects: [CGFloat] = [], at index: Int = 0) {
    let change = Self.change(for: size, known: loadedAspects[id], laidOutAt: laidOutAt)
    if change.revisesRow, aspects.indices.contains(index) {
      var next = aspects
      next[index] = change.record ?? laidOutAt
      let height = { JustifiedImageRows(aspects: $0, width: row.width).height }
      row.anchor.revised(delta: height(next) - height(aspects))
    }
    guard let aspect = change.record else { return }
    var transaction = Transaction()
    transaction.disablesAnimations = true
    withTransaction(transaction) { loadedAspects[id] = aspect }
  }

  /// The server no longer has it: its tile goes, and the rest close up.
  private func gone(_ id: String) {
    guard !missing.contains(id) else { return }
    row.anchor.revised()
    var transaction = Transaction()
    transaction.disablesAnimations = true
    withTransaction(transaction) { _ = missing.insert(id) }
  }
}

/// Lays out images by `JustifiedImageRows`, each at its exact frame.
struct JustifiedImagesLayout: Layout {
  let aspects: [CGFloat]
  /// How tall a lone image may stand.
  var loneMaxHeight = JustifiedImageRows.singleMaxHeight

  func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
    let width = max(0, proposal.width ?? 360)
    let rows = JustifiedImageRows(aspects: aspects, width: width, loneMaxHeight: loneMaxHeight)
    return CGSize(width: width, height: rows.height)
  }

  func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
    let rows = JustifiedImageRows(aspects: aspects, width: bounds.width, loneMaxHeight: loneMaxHeight)
    for (index, subview) in subviews.enumerated() {
      guard bounds.width > 0, index < rows.frames.count else {
        subview.place(at: bounds.origin, proposal: .zero)
        continue
      }
      let frame = rows.frames[index]
      subview.place(
        at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY),
        proposal: ProposedViewSize(frame.size)
      )
    }
  }
}

/// Justified rows: images keep their shapes, a row's images share one
/// height and fill the width, and the breaks between rows are chosen (in
/// order) to keep every row near a comfortable height. A wide panorama
/// gets a row to itself; a tall screenshot pairs with something square.
/// A row that can't fill the width without growing past the cap (a lone
/// tall screenshot) stays at the cap, leading-aligned.
nonisolated struct JustifiedImageRows: Equatable {
  static let spacing: CGFloat = 4
  static let cornerRadius: CGFloat = 14
  /// Shapes are laid out within this range: a stranger one gets a tile at its edge.
  static let aspects: ClosedRange<CGFloat> = 0.2...8
  /// A lone image may stand this tall (a phone screenshot would otherwise
  /// run to two screens).
  static let singleMaxHeight = MediaFrame.toolImageMaxHeight

  let frames: [CGRect]
  let height: CGFloat

  init(aspects raw: [CGFloat], width: CGFloat, loneMaxHeight: CGFloat = Self.singleMaxHeight) {
    let aspects = raw.map { $0.isFinite && $0 > 0 ? min(max($0, Self.aspects.lowerBound), Self.aspects.upperBound) : 1 }
    guard !aspects.isEmpty, width > 0 else {
      frames = []
      height = 0
      return
    }
    let spacing = Self.spacing
    if aspects.count == 1 {
      let h = min(width / aspects[0], loneMaxHeight)
      frames = [CGRect(x: 0, y: 0, width: min(width, h * aspects[0]), height: h)]
      height = h
      return
    }
    let target = width * 0.6
    let maxHeight = width * 0.9
    /// A row's height when it fills the width, and its cost: how far it is
    /// from the target, and a steep price for a row that can't fill.
    func rowHeight(_ range: Range<Int>) -> CGFloat {
      let gaps = spacing * CGFloat(range.count - 1)
      return max(0, width - gaps) / aspects[range].reduce(0, +)
    }
    func cost(_ range: Range<Int>) -> CGFloat {
      let h = rowHeight(range)
      var c = (h - target) * (h - target)
      if h > maxHeight { c += (h - maxHeight) * (h - maxHeight) * 20 }
      if range.count > 4 { c += 1e9 }
      return c
    }
    // Best breaks for the first i images, then walk back.
    let n = aspects.count
    var best = [CGFloat](repeating: .infinity, count: n + 1)
    var from = [Int](repeating: 0, count: n + 1)
    best[0] = 0
    for end in 1...n {
      for start in max(0, end - 4)..<end where best[start] < .infinity {
        let total = best[start] + cost(start..<end)
        if total < best[end] {
          best[end] = total
          from[end] = start
        }
      }
    }
    var ranges: [Range<Int>] = []
    var end = n
    while end > 0 {
      ranges.insert(from[end]..<end, at: 0)
      end = from[end]
    }
    var frames: [CGRect] = []
    var y: CGFloat = 0
    for range in ranges {
      let h = min(rowHeight(range), maxHeight)
      var x: CGFloat = 0
      for index in range {
        let w = h * aspects[index]
        frames.append(CGRect(x: x, y: y, width: w, height: h))
        x += w + spacing
      }
      y += h + spacing
    }
    self.frames = frames
    height = max(0, y - spacing)
  }

  /// Which corners of each tile are the group's own: the first and last tile
  /// of the first and last rows. Rows break the same way at any width a
  /// column has, so these hold before it's laid out.
  static func corners(aspects: [CGFloat], width: CGFloat = 370) -> [CACornerMask] {
    let frames = Self(aspects: aspects, width: width).frames
    guard let top = frames.first?.minY, let bottom = frames.last?.minY else { return aspects.map { _ in .all } }
    return frames.map { frame in
      let row = frames.filter { $0.minY == frame.minY }
      // Each row's end is its own: one held to the height cap stops short of the edge.
      let isLast = frame.maxX >= (row.map(\.maxX).max() ?? 0)
      var corners: CACornerMask = []
      if frame.minX == 0, frame.minY == top { corners.insert(.layerMinXMinYCorner) }
      if frame.minX == 0, frame.minY == bottom { corners.insert(.layerMinXMaxYCorner) }
      if isLast, frame.minY == top { corners.insert(.layerMaxXMinYCorner) }
      if isLast, frame.minY == bottom { corners.insert(.layerMaxXMaxYCorner) }
      return corners
    }
  }
}

// MARK: - Markdown images

/// An image a reply embeds, at its own shape on the prose's leading edge. It
/// takes no room until it's known to be there and what shape it is
/// (`MarkdownImageLoader`), then holds that place while its pixels load.
/// One that's gone, empty or no picture takes none.
struct MarkdownImage: View {
  let alt: String
  let onPreview: (TranscriptImagePreview) -> Void
  let onOpenFile: (AgentFileReference) -> Void
  private let source: MarkdownImageSource
  @Environment(\.mediaAvailability) private var availability
  @Environment(\.mediaFallbackPaths) private var fallbackPaths
  @Environment(\.agentImageOccurrence) private var occurrence
  @Environment(\.mediaBlockGap) private var gap
  @State private var place = MarkdownImagePlace()

  /// `fallbackFile` is the file the source names, when the caller has it.
  init(
    source: String,
    alt: String,
    server: OpenCodeServer,
    directory: String?,
    onPreview: @escaping (TranscriptImagePreview) -> Void,
    fallbackFile: AgentFileReference? = nil,
    onOpenFile: @escaping (AgentFileReference) -> Void = { _ in }
  ) {
    self.alt = alt
    self.onPreview = onPreview
    self.onOpenFile = onOpenFile
    self.source = MarkdownImageSource(source, server: server, directory: directory, file: fallbackFile)
  }

  private struct Asked: Equatable {
    var key: String
    var occurrence: String
  }

  var body: some View {
    let loader = MarkdownImageLoader.current
    let shown = loader.slot(for: source).shown
    content(shown, loader: loader)
      .frame(maxWidth: .infinity, alignment: .leading)
      .background { AgentImageRowAnchor.Placement(anchor: place.row.anchor) }
      .onGeometryChange(for: CGSize.self, of: { $0.size }) { size in
        place.row.width = size.width
        if shown.isCard { place.cardHeight = size.height }
      }
      .onMediaVisibilityChange { isVisible, isNear in
        place.isVisible = isVisible
        place.isNear = isNear
        report(to: loader)
      }
      // The same view can come to show another image (a cell used again).
      .onChange(of: Asked(key: source.key, occurrence: occurrence)) { report(to: loader) }
  }

  @ViewBuilder
  private func content(_ shown: MarkdownImageShown, loader: MarkdownImageLoader) -> some View {
    if let size = shown.frame {
      picture(shown, size: size, loader: loader)
    } else {
      switch shown.phase {
      case let .card(file): card(file)
      case let .outside(file, isLoading): outsideCard(file, isLoading: isLoading, loader: loader)
      case let .notFound(file): AgentImageStatusCard(file: file, status: .notFound)
      case .pending, .loaded, .missing, .stalled: Color.clear.frame(height: 0).accessibilityHidden(true)
      }
    }
  }

  private var name: String {
    if let file = source.file { return file.name }
    if !alt.isEmpty { return alt }
    if case let .web(url) = source.origin, !url.lastPathComponent.isEmpty, url.lastPathComponent != "/" { return url.lastPathComponent }
    return "Image"
  }

  private func report(to loader: MarkdownImageLoader) {
    guard place.isNear else { return loader.leave(place.token) }
    place.shownKey = source.key
    loader.show(source, at: place.token, .init(
      isVisible: place.isVisible, occurrence: occurrence, availability: availability, fallbackPaths: fallbackPaths,
      willChange: { [place, gap] old, new in place.willChange(from: old, to: new, gap: gap) }
    ))
  }

  private func picture(_ shown: MarkdownImageShown, size: CGSize, loader: MarkdownImageLoader) -> some View {
    // Before it has said where it is, a view draws what's in memory, so a cell
    // coming back never shows its placeholder first.
    let image = shown.image ?? (place.shownKey == source.key ? nil : loader.cachedImage(source))
    let radius = MediaFrame.cornerRadius
    let outline = RoundedRectangle(cornerRadius: radius, style: .continuous)
    let file = loader.resolvedFile(for: source)
    let open = {
      if let image {
        onPreview(.init(id: source.key, image: image, label: alt.isEmpty ? "Image" : alt))
      } else if shown.phase == .stalled {
        loader.retry(source)
      } else if let file {
        onOpenFile(file)
      }
    }
    return Button(action: open) {
      InlineImageFrame(aspect: size.width / max(size.height, 1)) {
        ZStack {
          InlineImageBacking(hasDarkInk: image != nil && shown.hasDarkInk)
          if let image {
            AgentImagePixels(mediaID: source.key, image: image, loadedAt: shown.loadedAt, radius: radius)
          } else if shown.phase == .stalled {
            Image(systemName: "arrow.clockwise").font(.title3).foregroundStyle(.secondary)
          } else {
            AgentImageWaiting()
          }
        }
      }
      .inlineImageEdge(outline)
    }
    .buttonStyle(.plain)
    .transcriptDragSource(
      image.map { .image(image: $0, name: name, file: file, server: source.server, directory: source.directory) },
      cornerRadius: radius
    )
    .inlineImageMenu(outline: outline, image: image, name: name, file: file, source: file == nil ? source.text : nil, open: open)
    .accessibilityLabel("Open \(alt.isEmpty ? "image" : alt)")
    .accessibilityValue(image != nil ? "" : shown.phase == .stalled ? "Couldn’t load image" : "Loading")
    .accessibilityHint(image == nil && shown.phase == .stalled ? "Tries again" : "")
  }

  /// There, but not a picture to draw in place: its card opens it.
  @ViewBuilder
  private func card(_ file: AgentFileReference?) -> some View {
    if let file {
      Button { onOpenFile(file) } label: { cardFace("chevron.right", detail: file.typeLabel) }
        .buttonStyle(.plain)
        .accessibilityLabel("Open \(name)")
        .accessibilityValue(file.typeLabel)
        .accessibilityIdentifier("markdown-image-card")
    } else if case let .web(url) = source.origin {
      Link(destination: url) { cardFace("arrow.up.right", detail: url.host() ?? "Image") }
        .buttonStyle(.plain)
        .accessibilityLabel("Open \(name)")
        .accessibilityIdentifier("markdown-image-card")
    }
  }

  private func cardFace(_ trailingSymbolName: String, detail: String) -> some View {
    FileAttachmentCard(name: name, symbolName: "photo", width: 260, trailingSymbolName: trailingSymbolName) {
      Text(detail)
    }
    .frame(minHeight: 44)
    .background(Color(.secondarySystemBackground), in: .rect(cornerRadius: MediaFrame.cornerRadius))
    .contentShape(.rect(cornerRadius: MediaFrame.cornerRadius))
  }

  private func outsideCard(_ file: AgentFileReference, isLoading: Bool, loader: MarkdownImageLoader) -> some View {
    Button { loader.allowOutside(source) } label: {
      AgentImageStatusCard(file: file, status: isLoading ? .loading : .outside)
    }
    .buttonStyle(.plain)
    .allowsHitTesting(!isLoading)
    .accessibilityLabel(file.name)
    .accessibilityValue(isLoading ? "Loading" : AgentImagePlan.outsideAccessibilityValue(for: file, in: source.directory))
    .accessibilityHint("Loads the image")
    .accessibilityIdentifier("markdown-image-outside")
  }

  /// Whether going from one state to another changes the row's height: a
  /// picture's frame coming or going, or a card without one.
  nonisolated static func revisesRow(
    hadImage: Bool,
    wasFailed: Bool,
    nextImage: Bool,
    nextFailed: Bool
  ) -> Bool {
    hadImage != nextImage || (!nextImage && wasFailed != nextFailed)
  }
}

/// Where a Markdown image is, for its loader and its row. Held in `@State`,
/// never observed.
private final class MarkdownImagePlace {
  let token = UUID()
  let row = InlineImageRow()
  var isVisible = false
  var isNear = false
  /// The image it last told the loader about.
  var shownKey: String?
  var cardHeight: CGFloat = 60
  nonisolated deinit {}  // swiftlang/swift#88036; see ConnectionMonitor

  /// Tells the row before its height changes, and by how much: `gap` is what
  /// the block takes around it while it shows something.
  func willChange(from old: MarkdownImageShown, to new: MarkdownImageShown, gap: CGFloat) {
    let toggles = old.isShown == new.isShown ? 0 : new.isShown ? gap : -gap
    let delta = height(new) - height(old) + toggles
    guard abs(delta) > 0.5 || MarkdownImage.revisesRow(
      hadImage: old.frame != nil, wasFailed: old.isCard, nextImage: new.frame != nil, nextFailed: new.isCard
    ) else { return }
    row.anchor.revised(delta: delta)
  }

  private func height(_ shown: MarkdownImageShown) -> CGFloat {
    if shown.isCard { return cardHeight }
    guard let size = shown.frame else { return 0 }
    return MediaFrame.fittedImageSize(aspect: size.width / max(size.height, 1), columnWidth: row.width).height
  }
}
