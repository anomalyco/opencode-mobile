import Dependencies
import SwiftUI

extension MarkdownBlocksView {
  /// A block an image's growth can start in: only these are ever clipped.
  static func holdsImages(_ block: OpenCodeMarkdownBlock, imageLinks: [URL] = []) -> Bool {
    if !imageLinks.isEmpty { return true }
    return switch block.kind {
    case .files, .image: true
    default: false
    }
  }
}

struct BlockImageLinks: View {
  let block: OpenCodeMarkdownBlock
  let urls: [URL]
  let onPreview: (TranscriptImagePreview) -> Void
  @Environment(\.transcriptLayoutTuning) private var tuning
  @Environment(\.linkPreviewRow) private var row
  var body: some View {
    if !urls.isEmpty {
      ImageLinkPreviews(urls: urls, occurrence: "\(row ?? "")|\(block.id)",
                        maxHeight: tuning.linkMaxHeight, onPreview: onPreview)
    }
  }
}

@MainActor
@Observable
final class ImageLinkThumbnailModel {
  nonisolated deinit {}  // swiftlang/swift#88036; see ConnectionMonitor
  private(set) var image: UIImage?
  private(set) var size: CGSize?
  /// Dark ink on a transparent background, lost on a dark page without a backing.
  private(set) var hasDarkInk = false
  private var generation = UUID()
  private let client: ImageLinkPreviewClient
  init(url: URL) {
    @Dependency(\.imageLinkPreviewClient) var client
    self.client = client
    image = client.cached(url)
    size = image?.size ?? client.cachedSize(url)
  }
  /// `revised` hears of a new size before it's taken on.
  func load(_ url: URL, revised: @escaping @MainActor (_ from: CGSize?, _ to: CGSize?) -> Void) async {
    if let image {
      hasDarkInk = await Self.hasDarkInk(image)
      return
    }
    let generation = UUID()
    self.generation = generation
    defer { if self.generation == generation { self.generation = UUID() } }
    let loaded: UIImage?
    if let cached = client.cached(url) { loaded = cached }
    else {
      loaded = await client.load(url) { [weak self] size in
        Task { @MainActor in
          guard let self, self.generation == generation else { return }
          self.resize(size, revised: revised)
        }
      }
    }
    guard !Task.isCancelled, self.generation == generation else { return }
    guard let loaded else {
      // Not now: a link seen before keeps its place. Gone: nobody remembers it.
      return resize(client.cachedSize(url), revised: revised)
    }
    let isDark = await Self.hasDarkInk(loaded)
    guard !Task.isCancelled, self.generation == generation else { return }
    // Header dimensions keep their exact aspect through downsampling rounding.
    resize(size ?? loaded.size, revised: revised)
    hasDarkInk = isDark
    image = loaded
  }

  @concurrent
  private nonisolated static func hasDarkInk(_ image: UIImage) async -> Bool { ImageDownsampling.hasDarkTransparentInk(image) }

  private func resize(_ size: CGSize?, revised: (CGSize?, CGSize?) -> Void) {
    guard self.size != size else { return }
    revised(self.size, size)
    self.size = size
  }
}

/// The prose keeps its original links, including while a read fails or waits.
/// A visible image reserves its aspect-fit space as soon as its header arrives.
struct ImageLinkPreviews: View {
  let urls: [URL]
  let occurrence: String
  let maxHeight: CGFloat
  let onPreview: (TranscriptImagePreview) -> Void
  @Environment(\.agentImageBlock) private var block
  @Environment(\.agentImageRowGrowth) private var rowGrowth
  @State private var laidOut: (place: String, height: CGFloat)?

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      ForEach(urls, id: \.self) { url in
        ImageLinkThumbnail(url: url, mediaID: "image-link:\(occurrence)|\(url.absoluteString)",
                           maxHeight: maxHeight, onPreview: onPreview)
      }
    }
    .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { height in
      if let laidOut, laidOut.place == occurrence, abs(height - laidOut.height) > 0.5, let block {
        rowGrowth?.add(block: block, delta: height - laidOut.height)
      }
      laidOut = (occurrence, height)
    }
  }
}

private struct ImageLinkThumbnail: View {
  let url: URL
  let mediaID: String
  let maxHeight: CGFloat
  let onPreview: (TranscriptImagePreview) -> Void
  @State private var model: ImageLinkThumbnailModel
  @State private var visible = false
  @State private var marker: AgentImageMarkerView?

  init(url: URL, mediaID: String, maxHeight: CGFloat, onPreview: @escaping (TranscriptImagePreview) -> Void) {
    self.url = url
    self.mediaID = mediaID
    self.maxHeight = maxHeight
    self.onPreview = onPreview
    _model = State(initialValue: ImageLinkThumbnailModel(url: url))
  }

  var body: some View {
    Group {
      if let size = model.size {
        picture(size: size).padding(.top, TranscriptMetrics.standard)
      } else {
        Color.clear.frame(height: 0)
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .background {
      TranscriptVisibilityMarker { shown, view in
        marker = view
        visible = shown
      }
    }
    .task(id: visible) {
      guard visible else { return }
      await model.load(url) { old, new in
        guard let marker else { return }
        let height = { (size: CGSize?) in Self.height(size, column: marker.bounds.width, maxHeight: maxHeight) }
        marker.contentRevised(delta: height(new) - height(old))
      }
    }
  }

  /// The whole block's height at `size`, the gap over it included.
  private static func height(_ size: CGSize?, column: CGFloat, maxHeight: CGFloat) -> CGFloat {
    guard let size else { return 0 }
    return TranscriptMetrics.standard
      + MediaFrame.fittedImageSize(aspect: size.width / max(size.height, 1), columnWidth: column, maxHeight: maxHeight).height
  }

  private func picture(size: CGSize) -> some View {
    let image = model.image
    let radius = MediaFrame.cornerRadius
    let outline = RoundedRectangle(cornerRadius: radius, style: .continuous)
    let open = {
      guard let image else { return }
      onPreview(.init(id: mediaID, image: image, label: url.lastPathComponent))
    }
    return Button(action: open) {
      // The header reserves exactly the picture's frame before its pixels land.
      InlineImageFrame(aspect: size.width / max(size.height, 1), maxHeight: maxHeight) {
        ZStack {
          InlineImageBacking(hasDarkInk: image != nil && model.hasDarkInk)
          if let image {
            MediaThumbnail(image: image, ids: [mediaID], fits: false, cornerRadius: radius)
          } else {
            AgentImageWaiting()
          }
        }
      }
      .inlineImageEdge(outline)
    }
    .buttonStyle(.plain)
    .allowsHitTesting(image != nil)
    .inlineImageMenu(outline: outline, image: image, name: url.lastPathComponent, source: url.absoluteString, open: open)
    .accessibilityHidden(image == nil)
    .accessibilityLabel("Open \(url.lastPathComponent)")
    .accessibilityIdentifier("image-link-preview")
  }
}

/// Reuse the transcript's viewport (mounted SwiftUI content can be far offscreen).
struct TranscriptVisibilityMarker: UIViewRepresentable {
  var countsWhileOpening = false
  let changed: (Bool, AgentImageMarkerView) -> Void
  func makeUIView(context: Context) -> AgentImageMarkerView {
    let view = AgentImageMarkerView()
    view.countsWhileOpening = countsWhileOpening
    return view
  }
  func updateUIView(_ view: AgentImageMarkerView, context: Context) {
    view.onVisibilityChange = { [weak view] visible in
      guard let view else { return }
      changed(visible, view)
    }
  }
  static func dismantleUIView(_ view: AgentImageMarkerView, coordinator: ()) {
    view.onVisibilityChange = nil
    view.dismantle()
  }
}
