import SwiftUI

/// Where a tile was when it came near the screen. A message's tiles are all mounted at once, however far they reach.
enum MediaTilePlace: Equatable {
  case away, near, inView
}

nonisolated struct MediaAttachmentRetryState: Equatable, Sendable {
  var failure: MediaAttachmentFailure?
  var attempt = 0
  /// The reader tapped it.
  var isRequested = false
  /// Waits for a faster link.
  var waitsForLink = false
  /// True once the server is known to serve sized copies, so a preview byte cap can be shown honestly.
  var hasPreviews = false
  /// A smaller copy than the one that is on its way.
  var interim: UIImage?

  /// Shows what a tap loads.
  var isHeld: Bool { (waitsForLink && !isRequested) || failure == .needsTap }

  var isTransientFailure: Bool {
    failure == .failed
  }

  mutating func beginLoad() {
    failure = nil
  }

  mutating func retry() {
    failure = nil
    attempt += 1
  }

  /// Loads what is held.
  mutating func request() {
    isRequested = true
    waitsForLink = false
    retry()
  }

  mutating func receive(_ event: MediaPreviewLoader.Event) {
    switch event {
    case let .held(isHeld, hasPreviews):
      waitsForLink = isHeld
      self.hasPreviews = hasPreviews
    case let .interim(data): interim = UIImage(data: data)
    }
  }
}

/// An image that isn't here yet, in its own space, and on a slow link a way to load it now.
struct MediaLoadingPlaceholder: View {
  let attachment: OpenCodeImageAttachment
  let load: MediaAttachmentRetryState
  var size: MediaPreviewSize = .medium
  let onPlace: (MediaTilePlace) -> Void

  var body: some View {
    InlineImageBacking()
      .overlay {
        if let image = load.interim {
          Image(uiImage: image).resizable().interpolation(.high).scaledToFill()
        }
      }
      .clipped()
      .overlay {
        if load.isHeld {
          label
        } else if load.isRequested {
          ProgressView().controlSize(.small)
        } else if load.interim == nil {
          AgentImageWaiting()
        }
      }
      .background {
        TranscriptVisibilityMarker(countsWhileOpening: true) { shown, view in
          onPlace(shown ? (view.isInView ? .inView : .near) : .away)
        }
      }
  }

  /// What the tap costs: the most the server sends for this size, or the original where there is only that.
  static func cost(_ attachment: OpenCodeImageAttachment, _ load: MediaAttachmentRetryState, size: MediaPreviewSize) -> String? {
    if load.failure == .needsTap || !load.hasPreviews {
      return attachment.byteCount?.formatted(.byteCount(style: .file))
    }
    guard let bytes = attachment.byteCount, bytes < size.maxBytes else {
      return "up to \(Int64(size.maxBytes).formatted(.byteCount(style: .file)))"
    }
    return bytes.formatted(.byteCount(style: .file))
  }

  static func title(_ attachment: OpenCodeImageAttachment, _ load: MediaAttachmentRetryState, size: MediaPreviewSize) -> String {
    ["Load Image", cost(attachment, load, size: size)].compactMap { $0 }.joined(separator: ", ")
  }

  private var label: some View {
    ViewThatFits(in: .horizontal) {
      Label(Self.title(attachment, load, size: size), systemImage: "arrow.down.circle").fixedSize()
      Label("Load", systemImage: "arrow.down.circle").fixedSize()
      Image(systemName: "arrow.down.circle")
    }
    .font(.footnote.weight(.medium))
    .labelStyle(.titleAndIcon)
    .foregroundStyle(.primary)
    .dynamicTypeSize(...DynamicTypeSize.accessibility1)
    .padding(.horizontal, 10)
    .padding(.vertical, 6)
    .background(.regularMaterial, in: .capsule)
    .padding(6)
  }
}
