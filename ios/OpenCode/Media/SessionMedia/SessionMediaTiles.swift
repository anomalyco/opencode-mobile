import Dependencies
import Synchronization
import SwiftUI
import UIKit

// MARK: - Months

/// The Media tab's months, newest first: each item goes under the month its
/// message was sent in (OpenCode IDs carry their time). An item with no time
/// of its own (an app-made ID) joins the month of the item before it.
nonisolated struct SessionMediaMonth: Equatable, Sendable, Identifiable {
  /// `yyyy-MM`, or `undated` when nothing before it had a time either.
  var id: String
  var title: String
  var items: [SessionMediaItem]

  static func group(_ items: [SessionMediaItem], now: Date, calendar: Calendar = .current) -> [SessionMediaMonth] {
    var months: [SessionMediaMonth] = []
    var last: (id: String, title: String)?
    for item in items {
      let key: (id: String, title: String)
      if let date = TranscriptTimeStamps.date(ofID: item.rowID, now: now) {
        key = (identifier(date, calendar: calendar), title(date, now: now, calendar: calendar))
      } else {
        key = last ?? ("undated", "Earlier")
      }
      last = key
      if months.last?.id == key.id {
        months[months.count - 1].items.append(item)
      } else {
        months.append(SessionMediaMonth(id: key.id, title: key.title, items: [item]))
      }
    }
    return months
  }

  private static func identifier(_ date: Date, calendar: Calendar) -> String {
    let parts = calendar.dateComponents([.year, .month], from: date)
    return String(format: "%04d-%02d", parts.year ?? 0, parts.month ?? 0)
  }

  /// “This Month”, a month this year by name (“September”), else with its
  /// year (“December 2025”).
  static func title(_ date: Date, now: Date, calendar: Calendar = .current) -> String {
    if calendar.isDate(date, equalTo: now, toGranularity: .month) { return "This Month" }
    let style: Date.FormatStyle = calendar.isDate(date, equalTo: now, toGranularity: .year)
      ? .dateTime.month(.wide)
      : .dateTime.month(.wide).year()
    return date.formatted(style.locale(calendar.locale ?? .current))
  }
}

// MARK: - Tile previews

/// A tile's picture and length: an image file's own pixels, a video's first
/// frame, and a video's or voice note's duration.
nonisolated struct SessionMediaTilePreview: Sendable {
  var image: UIImage?
  var duration: TimeInterval?
}

/// Reads tile previews for media files, two at a time and the latest to appear
/// first, so a fast scroll fills what it stops on. Only files in the session's
/// folder are read: an outside path boots another server location, so it's read
/// only when opened. Nothing is read on a constrained path (Low Data Mode).
///
/// Pictures live in the cache the transcript shares, within its budget, and on
/// disk; only lengths are kept here. A read that fails is tried again the next
/// time the tile appears.
nonisolated enum SessionMediaTileLoader {
  /// Long-edge pixels of a tile picture: three columns at 3× is about 400.
  static let tilePixels = 480
  /// A tile is a square crop, so a wide or tall picture keeps this many pixels
  /// on its short edge.
  private static let tileShortEdge = 400
  /// An image or a video that can't stream is downloaded whole only up to this.
  static let downloadLimit: Int64 = 25 * 1024 * 1024
  private static let maxDurations = 4_096

  private static let queue = SessionTileQueue()
  private static let durations = Mutex(RecencyMap<String, TimeInterval>())

  /// By the file itself: two sessions in different folders can both name
  /// `docs/render.png`.
  static func key(_ reference: AgentFileReference, server: OpenCodeServer, directory: String?) -> String {
    server.persistenceID + "|" + (reference.target(in: directory)?.absolutePath ?? reference.path)
  }

  private static func pixelKey(_ key: String) -> String { "session-tile:" + key }

  /// What's been read, from memory only.
  static func cached(_ reference: AgentFileReference, server: OpenCodeServer, directory: String?) -> SessionMediaTilePreview? {
    let key = key(reference, server: server, directory: directory)
    @Dependency(\.transcriptImageCache) var pixels
    var preview = SessionMediaTilePreview(
      image: pixels.image(forKey: pixelKey(key)), duration: durations.withLock { $0.value(forKey: key) }
    )
    if reference.kind.isTimeBased, preview.image == nil || preview.duration == nil,
       let poster = VideoPosterLoader.cached(reference, server: server, directory: directory, bucket: tilePixels) {
      preview.image = preview.image ?? poster.image
      preview.duration = preview.duration ?? poster.duration
    }
    return preview.image == nil && preview.duration == nil ? nil : preview
  }

  /// Keeps `preview` for `reference` as if it had been read (tests).
  static func remember(_ preview: SessionMediaTilePreview?, for reference: AgentFileReference, server: OpenCodeServer, directory: String?) {
    let key = key(reference, server: server, directory: directory)
    @Dependency(\.transcriptImageCache) var pixels
    if let image = preview?.image { pixels.insert(image, forKey: pixelKey(key)) } else { pixels.remove(forKey: pixelKey(key)) }
    durations.withLock { durations in
      guard let duration = preview?.duration else {
        durations.remove(key)
        return
      }
      durations.set(duration, forKey: key)
      while durations.count > maxDurations { durations.removeOldest() }
    }
  }

  /// Whether a tile may read `reference` at all. Outside-project files are
  /// checked against their folder listing first and read through an anchored root.
  static func reads(_ reference: AgentFileReference, directory: String?) -> Bool {
    if reference.movieBlob != nil { return true }
    return reference.kind.isMedia && reference.target(in: directory) != nil
  }

  /// Fetches an uncached `media:` image blob for an idle thumbnail unless the
  /// network is constrained (Low Data Mode).
  static func loadBlobData(server: OpenCodeServer, hash: String) async -> Data? {
    guard !NetworkPathMonitor.shared.isConstrained else { return nil }
    guard case let .loaded(data) = await MediaReferenceResolver.loadData(server: server, hash: hash) else { return nil }
    return data
  }

  /// Nil when there's nothing to show, or nobody waiting for it any more.
  static func load(_ reference: AgentFileReference, server: OpenCodeServer, directory: String?) async -> SessionMediaTilePreview? {
    if let hit = cached(reference, server: server, directory: directory), hit.image != nil || reference.kind == .audio { return hit }
    guard reads(reference, directory: directory), !NetworkPathMonitor.shared.isConstrained else { return nil }
    if reference.movieBlob == nil, let target = reference.target(in: directory),
       !AgentImagePlan.isInside(target, directory: directory) {
      @Dependency(\.mediaAvailability) var availability
      let state = await availability.resolve(reference, server: server, directory: directory)
      guard !Task.isCancelled, state.media != nil else { return nil }
    }
    let preview: SessionMediaTilePreview?
    if reference.kind.isTimeBased {
      preview = await VideoPosterLoader.load(reference, server: server, directory: directory, bucket: tilePixels)
        .map { SessionMediaTilePreview(image: $0.image, duration: $0.duration) }
      // The poster is kept where every video's is; only its length is ours.
      if let duration = preview?.duration {
        let key = key(reference, server: server, directory: directory)
        durations.withLock { durations in
          durations.set(duration, forKey: key)
          while durations.count > maxDurations { durations.removeOldest() }
        }
      }
    } else {
      guard !reference.isVectorImage else { return nil }
      let key = key(reference, server: server, directory: directory)
      preview = await queue.load(key) { await picture(reference, key: key, server: server, directory: directory) }
        .map { SessionMediaTilePreview(image: $0) }
    }
    guard let preview, !Task.isCancelled, preview.image != nil || preview.duration != nil else { return nil }
    return preview
  }

  @concurrent
  private static func picture(
    _ reference: AgentFileReference, key: String, server: OpenCodeServer, directory: String?
  ) async -> UIImage? {
    @Dependency(\.transcriptImageCache) var pixels
    @Dependency(\.mediaThumbnailDiskCache) var disk
    guard let target = reference.target(in: directory),
          let pair = await AgentFileLoader.readRequests(for: target, in: directory, server: server) else { return nil }
    do {
      var request = pair.primary
      let probe: AgentFileProbe
      do {
        probe = try await AgentFileLoader.probe(request, server: server)
      } catch AgentFileError.notFound {
        guard let fallback = pair.fallback else { throw AgentFileError.notFound }
        request = fallback
        probe = try await AgentFileLoader.probe(request, server: server)
      }
      let diskKey = probe.entityTag.map {
        MediaThumbnailDiskCache.cacheKey(source: pixelKey(key), entityTag: $0, bucket: tilePixels)
      }
      if let diskKey, let image = await disk.load(key: diskKey) {
        pixels.insert(image, forKey: pixelKey(key))
        return image
      }
      guard (probe.size ?? 0) <= downloadLimit else { return nil }
      try Task.checkCancellation()
      let url = try await AgentFileLoader.download(
        request, to: AgentFileLoader.cacheURL(server: server, absolutePath: target.absolutePath, name: reference.name),
        server: server, maxBytes: downloadLimit, progress: { _, _ in }
      )
      try Task.checkCancellation()
      // Refuses what isn't safe to decode, from its header.
      guard let image = ImageDownsampling.thumbnail(contentsOf: url, maxLongEdge: tilePixels, minShortEdge: tileShortEdge) else { return nil }
      pixels.insert(image, forKey: pixelKey(key))
      if let diskKey { await disk.store(image, key: diskKey) }
      return image
    } catch {
      return nil // Logged where it failed.
    }
  }

  /// “0:08”, “12:04”, “1:02:03”.
  static func durationText(_ seconds: TimeInterval) -> String {
    ClockText.duration(seconds)
  }
}

/// One read per tile picture, whoever asks, two at a time. The latest asked for
/// goes first, and one nobody waits for any more is dropped, or stopped.
private actor SessionTileQueue {
  static let concurrentReads = 2

  private struct Read {
    let id = UUID()
    var order: Int
    var waiters: [UUID: CheckedContinuation<UIImage?, Never>] = [:]
    let work: @Sendable () async -> UIImage?
    var task: Task<Void, Never>?
  }

  private var reads: [String: Read] = [:]
  private var active = 0
  private var nextOrder = 0

  func load(_ key: String, work: @escaping @Sendable () async -> UIImage?) async -> UIImage? {
    let waiter = UUID()
    return await withTaskCancellationHandler {
      await withCheckedContinuation { continuation in
        guard !Task.isCancelled else { return continuation.resume(returning: nil) }
        nextOrder += 1
        var read = reads[key] ?? Read(order: nextOrder, work: work)
        read.order = nextOrder
        read.waiters[waiter] = continuation
        reads[key] = read
        pump()
      }
    } onCancel: {
      Task { await self.leave(key, waiter: waiter) }
    }
  }

  private func leave(_ key: String, waiter: UUID) {
    guard let continuation = reads[key]?.waiters.removeValue(forKey: waiter) else { return }
    continuation.resume(returning: nil)
    guard reads[key]?.waiters.isEmpty == true else { return }
    // Its place is given up when its task ends, so no more than two ever run.
    reads[key]?.task?.cancel()
    reads[key] = nil
  }

  private func pump() {
    while active < Self.concurrentReads,
          let key = reads.filter({ $0.value.task == nil }).max(by: { $0.value.order < $1.value.order })?.key,
          let read = reads[key] {
      active += 1
      reads[key]?.task = Task {
        let image = await read.work()
        finished(key, id: read.id, image)
      }
    }
  }

  private func finished(_ key: String, id: UUID, _ image: UIImage?) {
    active -= 1
    if let read = reads[key], read.id == id {
      reads[key] = nil
      for continuation in read.waiters.values { continuation.resume(returning: image) }
    }
    pump()
  }
}

// MARK: - Tile

/// One square of the Media grid: the picture where there is one (a held
/// image's thumbnail, an image file's pixels, a video's frame), a video's
/// play mark and length, and for audio its own tile: a waveform drawn from
/// its name over a tint, with a note mark and length. Never glass.
struct SessionMediaTile: View {
  let item: SessionMediaItem
  let server: OpenCodeServer
  let directory: String?
  var isPressed = false
  @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
  @Environment(\.colorSchemeContrast) private var contrast
  /// Held only while on screen; the cache keeps what it has room for.
  @State private var preview: SessionMediaTilePreview?
  @State private var loadedThumbnail: UIImage?
  @State private var loadFailed = false

  @State private var hasDarkInk = false

  static let cornerRadius: CGFloat = 4
  /// A held image's bucket: what tool mosaics decode, and big enough here.
  static let heldImageEdge = ImageDownsampling.mosaicThumbnailLongEdge

  private var reference: AgentFileReference? {
    if case let .file(reference) = item.mediaPage { return reference }
    return nil
  }

  private var kind: AgentFileReference.Kind {
    reference?.kind ?? .image
  }

  var body: some View {
    let shape = RoundedRectangle(cornerRadius: Self.cornerRadius, style: .continuous)
    let shown = preview ?? reference.flatMap { SessionMediaTileLoader.cached($0, server: server, directory: directory) }
    Color.clear
      .aspectRatio(1, contentMode: .fit)
      .overlay { picture(shown) }
      .overlay(alignment: .bottomLeading) { badge(shown) }
      .overlay { if isPressed { Color.black.opacity(0.18) } }
      .background {
        if hasDarkInk {
          InlineImageBacking(hasDarkInk: true)
        } else {
          Color(.secondarySystemFill)
        }
      }
      .clipShape(shape)
      .overlay(shape.strokeBorder(MediaFrame.hairline, lineWidth: MediaFrame.hairlineWidth))
      .contentShape(shape)
      .background {
        if let reference { Color.clear.mediaZoomSource(id: reference.zoomSourceID, cornerRadius: Self.cornerRadius) }
      }
      .accessibilityElement(children: .ignore)
      .accessibilityLabel(SessionMediaCard.title(of: item))
      .accessibilityValue(accessibilityValue(shown))
      .accessibilityAddTraits(kind == .audio ? .isButton : [.isButton, .isImage])
      .task(id: item.id) { await load() }
      .task(id: shownImage(shown).map(ObjectIdentifier.init)) {
        guard kind == .image, let image = shownImage(shown) else {
          if hasDarkInk { hasDarkInk = false }
          return
        }
        let dark = await Self.checkDarkInk(image)
        guard !Task.isCancelled else { return }
        if hasDarkInk != dark { hasDarkInk = dark }
      }
      .onDisappear {
        preview = nil
        loadedThumbnail = nil
        hasDarkInk = false
      }
  }

  private func shownImage(_ shown: SessionMediaTilePreview?) -> UIImage? {
    switch item.mediaPage {
    case let .image(attachment): loadedThumbnail ?? Self.heldImage(attachment)
    case .file: shown?.image
    case nil: nil
    }
  }

  @concurrent
  private nonisolated static func checkDarkInk(_ image: UIImage) async -> Bool {
    ImageDownsampling.hasDarkTransparentInk(image)
  }

  /// A held image already in memory at a size worth showing.
  static func heldImage(_ attachment: OpenCodeImageAttachment) -> UIImage? {
    MediaReferenceResolver.cachedThumbnail(for: attachment, maxLongEdge: heldImageEdge)
      ?? MediaReferenceResolver.cachedThumbnail(for: attachment)
  }

  @ViewBuilder
  private func picture(_ shown: SessionMediaTilePreview?) -> some View {
    switch item.mediaPage {
    case let .image(attachment):
      if let image = loadedThumbnail ?? Self.heldImage(attachment) {
        // The viewer flies out of this view and back into it.
        MediaThumbnail(image: image, ids: [attachment.id], cornerRadius: Self.cornerRadius)
      } else if attachment.isUnavailable {
        glyph("exclamationmark.triangle")
      } else {
        waiting
      }
    case .file:
      if kind == .audio {
        SessionMediaAudioArt(seed: item.id)
      } else if let image = shown?.image {
        Image(uiImage: image).resizable().scaledToFill()
      } else if kind == .image {
        waiting
      }
      // A video with no frame yet is a plain tile: its badge has the play mark.
    case nil:
      EmptyView()
    }
  }

  /// A tap opens the viewer either way, which says what went wrong.
  @ViewBuilder private var waiting: some View {
    if loadFailed {
      glyph("photo")
    } else {
      MediaWaitingSpinner(tint: .secondary, size: .small)
    }
  }

  @ViewBuilder
  private func badge(_ shown: SessionMediaTilePreview?) -> some View {
    if kind == .video || kind == .audio {
      HStack(spacing: 3) {
        Image(systemName: kind == .audio ? "music.note" : "play.fill")
          .font(.system(size: 9, weight: .bold))
        if let duration = shown?.duration {
          Text(SessionMediaTileLoader.durationText(duration)).monospacedDigit()
        }
      }
      .font(.caption2.weight(.semibold))
      .dynamicTypeSize(...DynamicTypeSize.xLarge)
      .foregroundStyle(.white)
      .padding(.horizontal, 5)
      .frame(height: 18)
      .background(
        .black.opacity(reduceTransparency || contrast == .increased ? 0.85 : 0.6),
        in: .rect(cornerRadius: Self.cornerRadius, style: .continuous)
      )
      .padding(5)
    }
  }

  private func glyph(_ name: String) -> some View {
    Image(systemName: name)
      .font(.title2)
      .foregroundStyle(.secondary)
  }

  private func accessibilityValue(_ shown: SessionMediaTilePreview?) -> String {
    let what = switch kind {
    case .video: "Video"
    case .audio: "Audio"
    default: "Image"
    }
    return [what, shown?.duration.map(SessionMediaTileLoader.durationText)].compactMap { $0 }.joined(separator: ", ")
  }

  private func load() async {
    loadFailed = false
    switch item.mediaPage {
    case let .image(attachment):
      guard Self.heldImage(attachment) == nil, !attachment.isUnavailable else { return }
      let result = await MediaReferenceResolver.loadImage(server: server, attachment: attachment, maxLongEdge: Self.heldImageEdge)
      guard !Task.isCancelled else { return }
      switch result {
      case let .success(image): loadedThumbnail = image
      case .failure: loadFailed = true
      }
    case let .file(reference):
      let loaded = await SessionMediaTileLoader.load(reference, server: server, directory: directory)
      guard !Task.isCancelled else { return }
      preview = loaded
      loadFailed = loaded?.image == nil
    case nil:
      break
    }
  }
}

/// An audio tile's own art: bars of a still waveform over a deep tint, both
/// drawn the same for the same file.
private struct SessionMediaAudioArt: View {
  let seed: String

  private var hash: UInt64 { UInt64(truncatingIfNeeded: seed.utf8.reduce(5381) { ($0 &* 33) &+ Int($1) }) }

  /// One of a few deep tints, the same for the same file.
  private var tint: Color {
    let tints = [
      Color(red: 0.27, green: 0.20, blue: 0.58),
      Color(red: 0.09, green: 0.34, blue: 0.43),
      Color(red: 0.47, green: 0.18, blue: 0.32),
      Color(red: 0.42, green: 0.28, blue: 0.10),
    ]
    return tints[Int(hash % UInt64(tints.count))]
  }

  private var heights: [CGFloat] {
    var state = hash
    return (0..<11).map { index in
      state = state &* 6364136223846793005 &+ 1442695040888963407
      let noise = CGFloat((state >> 33) % 1000) / 1000
      let envelope = sin(CGFloat(index + 1) / 12 * .pi)
      return 0.18 + 0.82 * envelope * (0.45 + 0.55 * noise)
    }
  }

  var body: some View {
    GeometryReader { box in
      let width = box.size.width * 0.66
      let bar = width / 11 * 0.55
      HStack(alignment: .center, spacing: width / 11 * 0.45) {
        ForEach(Array(heights.enumerated()), id: \.offset) { _, height in
          Capsule()
            .fill(.white.opacity(0.9))
            .frame(width: bar, height: box.size.height * 0.46 * height)
        }
      }
      .frame(width: box.size.width, height: box.size.height)
    }
    .background(tint)
    .accessibilityHidden(true)
  }
}

// MARK: - Grid

/// The Media tab as a collection view: a section per month under a pinned
/// header, adaptive square columns at least `minimumTile` wide with tight
/// gutters, hosted tiles, selection through the delegate.
struct SessionMediaGrid: UIViewRepresentable {
  let months: [SessionMediaMonth]
  let server: OpenCodeServer
  let directory: String?
  let footer: String?
  let onSelect: (SessionMediaItem) -> Void

  static let minimumTile: CGFloat = 104
  static let gutter: CGFloat = 3
  static let inset: CGFloat = 8

  /// How many columns fit: as many tiles at least `minimumTile` wide as the
  /// width takes, with gutters between and the insets either side.
  static func columns(width: CGFloat) -> Int {
    max(1, Int((width - 2 * inset + gutter) / (minimumTile + gutter)))
  }

  func makeCoordinator() -> Coordinator { Coordinator() }

  func makeUIView(context: Context) -> UICollectionView {
    let coordinator = context.coordinator
    let layout = UICollectionViewCompositionalLayout { _, environment in
      let columns = Self.columns(width: environment.container.effectiveContentSize.width)
      let fraction = 1 / CGFloat(columns)
      let item = NSCollectionLayoutItem(layoutSize: .init(widthDimension: .fractionalWidth(fraction), heightDimension: .fractionalHeight(1)))
      let row = NSCollectionLayoutGroup.horizontal(
        layoutSize: .init(
          widthDimension: .fractionalWidth(1),
          heightDimension: .absolute(((environment.container.effectiveContentSize.width - 2 * Self.inset - CGFloat(columns - 1) * Self.gutter) / CGFloat(columns)).rounded(.down))
        ),
        repeatingSubitem: item,
        count: columns
      )
      row.interItemSpacing = .fixed(Self.gutter)
      let section = NSCollectionLayoutSection(group: row)
      section.interGroupSpacing = Self.gutter
      section.contentInsets = .init(top: 0, leading: Self.inset, bottom: 12, trailing: Self.inset)
      let header = NSCollectionLayoutBoundarySupplementaryItem(
        layoutSize: .init(widthDimension: .fractionalWidth(1), heightDimension: .estimated(34)),
        elementKind: UICollectionView.elementKindSectionHeader,
        alignment: .top
      )
      header.pinToVisibleBounds = true
      header.zIndex = 2
      section.boundarySupplementaryItems = [header]
      return section
    }
    let configuration = UICollectionViewCompositionalLayoutConfiguration()
    let footer = NSCollectionLayoutBoundarySupplementaryItem(
      layoutSize: .init(widthDimension: .fractionalWidth(1), heightDimension: .estimated(44)),
      elementKind: UICollectionView.elementKindSectionFooter,
      alignment: .bottom
    )
    configuration.boundarySupplementaryItems = [footer]
    layout.configuration = configuration
    let collectionView = UICollectionView(frame: .zero, collectionViewLayout: layout)
    collectionView.backgroundColor = .clear
    collectionView.alwaysBounceVertical = true
    collectionView.contentInset.bottom = 16
    collectionView.accessibilityIdentifier = "session-media-grid"
    collectionView.delegate = coordinator
    coordinator.configure(collectionView)
    coordinator.update(self, animated: false)
    return collectionView
  }

  func updateUIView(_ collectionView: UICollectionView, context: Context) {
    context.coordinator.update(self, animated: collectionView.window != nil)
  }

  @MainActor
  final class Coordinator: NSObject, UICollectionViewDelegate {
    private var dataSource: UICollectionViewDiffableDataSource<String, String>?
    private var months: [SessionMediaMonth] = []
    private var itemsByID: [String: SessionMediaItem] = [:]
    private var footer: String?
    private var server: OpenCodeServer?
    private var directory: String?
    private var onSelect: (SessionMediaItem) -> Void = { _ in }

    func configure(_ collectionView: UICollectionView) {
      let cell = UICollectionView.CellRegistration<UICollectionViewCell, String> { [weak self] cell, _, id in
        guard let self, let item = self.itemsByID[id], let server = self.server else { return }
        let directory = self.directory
        cell.configurationUpdateHandler = { cell, state in
          cell.contentConfiguration = UIHostingConfiguration {
            SessionMediaTile(item: item, server: server, directory: directory, isPressed: state.isHighlighted)
          }
          .margins(.all, 0)
        }
        cell.isAccessibilityElement = false
        cell.accessibilityIdentifier = "session-media-tile"
      }
      let header = UICollectionView.SupplementaryRegistration<UICollectionViewListCell>(
        elementKind: UICollectionView.elementKindSectionHeader
      ) { [weak self] view, _, indexPath in
        var content = UIListContentConfiguration.header()
        content.text = self?.months[safe: indexPath.section]?.title
        // Quiet, like the model picker's section headers: footnote, secondary.
        content.textProperties.font = .preferredFont(forTextStyle: .footnote).withWeight(.medium)
        content.textProperties.adjustsFontForContentSizeCategory = true
        content.textProperties.color = .secondaryLabel
        content.directionalLayoutMargins = .init(top: 10, leading: 10, bottom: 6, trailing: 10)
        view.contentConfiguration = content
        // Pinned, it covers the tiles scrolling under it.
        var background = UIBackgroundConfiguration.clear()
        background.backgroundColor = .systemBackground.withAlphaComponent(0.92)
        view.backgroundConfiguration = background
        view.accessibilityTraits.insert(.header)
      }
      let footer = UICollectionView.SupplementaryRegistration<UICollectionViewListCell>(
        elementKind: UICollectionView.elementKindSectionFooter
      ) { [weak self] view, _, _ in
        var content = UIListContentConfiguration.footer()
        content.text = self?.footer
        content.textProperties.alignment = .center
        view.contentConfiguration = content
        view.backgroundConfiguration = .clear()
      }
      let dataSource = UICollectionViewDiffableDataSource<String, String>(collectionView: collectionView) { collectionView, indexPath, id in
        collectionView.dequeueConfiguredReusableCell(using: cell, for: indexPath, item: id)
      }
      dataSource.supplementaryViewProvider = { collectionView, kind, indexPath in
        kind == UICollectionView.elementKindSectionHeader
          ? collectionView.dequeueConfiguredReusableSupplementary(using: header, for: indexPath)
          : collectionView.dequeueConfiguredReusableSupplementary(using: footer, for: indexPath)
      }
      self.dataSource = dataSource
    }

    func update(_ grid: SessionMediaGrid, animated: Bool) {
      onSelect = grid.onSelect
      server = grid.server
      directory = grid.directory
      let items = grid.months.flatMap(\.items)
      let next = Dictionary(items.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
      let changed = items.map(\.id).filter { id in itemsByID[id].map { $0 != next[id] } ?? false }
      guard grid.months != months || footer != grid.footer else { return }
      let structural = Self.shape(grid.months) != Self.shape(months)
      months = grid.months
      itemsByID = next
      footer = grid.footer
      var snapshot = NSDiffableDataSourceSnapshot<String, String>()
      for month in grid.months {
        snapshot.appendSections([month.id])
        snapshot.appendItems(month.items.map(\.id), toSection: month.id)
      }
      snapshot.reconfigureItems(changed)
      dataSource?.apply(snapshot, animatingDifferences: animated && structural)
    }

    /// The sections and their items' order, without the items' content.
    private static func shape(_ months: [SessionMediaMonth]) -> [String] {
      months.map { month in ([month.id] + month.items.map(\.id)).joined(separator: "|") }
    }

    func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
      collectionView.deselectItem(at: indexPath, animated: true)
      guard let id = dataSource?.itemIdentifier(for: indexPath), let item = itemsByID[id] else { return }
      onSelect(item)
    }
  }
}

private extension UIFont {
  func withWeight(_ weight: UIFont.Weight) -> UIFont {
    let descriptor = fontDescriptor.addingAttributes([.traits: [UIFontDescriptor.TraitKey.weight: weight]])
    return UIFont(descriptor: descriptor, size: pointSize)
  }
}
