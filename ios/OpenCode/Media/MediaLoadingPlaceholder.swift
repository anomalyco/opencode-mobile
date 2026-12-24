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
    case let .held(isHeld): waitsForLink = isHeld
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
    Color(.secondarySystemBackground)
      .overlay {
        if let image = load.interim {
          Image(uiImage: image).resizable().interpolation(.high).scaledToFill()
        }
      }
      .clipped()
      .overlay {
        if load.isHeld {
          label
        } else if load.isRequested || load.interim == nil {
          ProgressView().controlSize(.small)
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
    if load.failure == .needsTap { return attachment.byteCount?.formatted(.byteCount(style: .file)) }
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

/// Shown when a `media:<hash>` reference answers 404 or arrives as the
/// server's `[media unavailable: <name> (<mime>)]` placeholder.
struct MediaAttachmentUnavailableView: View {
  var name: String?
  var compact = false
  var onRetry: (() -> Void)? = nil
  var isTransientFailure = false

  private var displayTitle: String {
    if let name = name?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty {
      return name
    }
    return "Image"
  }

  private var subtitle: String {
    isTransientFailure ? "Couldn’t load image" : "Media unavailable"
  }

  var body: some View {
    if compact {
      ZStack {
        Color(.secondarySystemBackground)
        Image(systemName: "photo.badge.exclamationmark")
          .font(.caption)
          .foregroundStyle(.secondary)
          .accessibilityHidden(true)
      }
      .accessibilityElement(children: .ignore)
      .accessibilityLabel(displayTitle)
      .accessibilityValue(subtitle)
      .accessibilityIdentifier("media-unavailable")
    } else {
      let content = VStack(spacing: 6) {
        Image(systemName: isTransientFailure ? "arrow.clockwise" : "photo.badge.exclamationmark")
          .font(.title3)
          .foregroundStyle(.secondary)
          .accessibilityHidden(true)
        Text(displayTitle)
          .font(.caption.weight(.medium))
          .foregroundStyle(.primary)
          .lineLimit(1)
          .truncationMode(.middle)
        Text(subtitle)
          .font(.caption2)
          .foregroundStyle(.secondary)
          .lineLimit(1)
      }
      .padding(10)
      .frame(maxWidth: .infinity, maxHeight: .infinity)
      .background(Color(.secondarySystemBackground))
      if let onRetry, isTransientFailure {
        Button(action: onRetry) { content }
          .buttonStyle(.plain)
          .accessibilityElement(children: .ignore)
          .accessibilityLabel(displayTitle)
          .accessibilityValue(subtitle)
          .accessibilityHint("Tries again")
          .accessibilityIdentifier("media-unavailable")
      } else {
        content
          .accessibilityElement(children: .ignore)
          .accessibilityLabel(displayTitle)
          .accessibilityValue(subtitle)
          .accessibilityIdentifier("media-unavailable")
      }
    }
  }
}
