import SwiftUI

/// The two-line file card desktop uses for attachments (session-ui
/// `AttachmentCard`): the name above a type label, here with a type glyph.
struct FileAttachmentCard<Detail: View>: View {
  let name: String
  let symbolName: String
  var width: CGFloat = 200
  var height: CGFloat? = nil
  var detailLines = 1
  /// A quiet glyph after the text, such as play for media.
  var trailingSymbolName: String? = nil
  @ViewBuilder var detail: Detail

  var body: some View {
    HStack(spacing: 10) {
      Image(systemName: symbolName)
        .font(.title3)
        .foregroundStyle(.secondary)
        .frame(width: 28)
        .accessibilityHidden(true)
      VStack(alignment: .leading, spacing: 2) {
        Text(name)
          .font(.subheadline.weight(.medium))
          .foregroundStyle(.primary)
          .lineLimit(1)
          .truncationMode(.middle)
        detail
          .font(.caption)
          .foregroundStyle(.secondary)
          .lineLimit(detailLines)
      }
      Spacer(minLength: 0)
      if let trailingSymbolName {
        Image(systemName: trailingSymbolName)
          .font(.caption.weight(.semibold))
          .foregroundStyle(.tertiary)
          .accessibilityHidden(true)
      }
    }
    .padding(.horizontal, TranscriptMetrics.standard)
    .padding(.vertical, 10)
    .frame(width: width, alignment: .leading)
    .frame(minHeight: height ?? 0)
  }
}

/// Sent files on a user message, trailing like the message's images. An
/// uploaded file opens in the viewer from the server's copy.
struct TranscriptFileChips: View {
  let files: [OpenCodeTranscriptFile]
  var onOpen: ((AgentFileReference) -> Void)? = nil
  /// The trailing card's corners, tight where it meets another surface of
  /// its message's run (`UserMessageRun`).
  var trailingCorners = UserSurfaceCorners.round

  var body: some View {
    ScrollView(.horizontal) {
      HStack(spacing: TranscriptMetrics.clustered) {
        ForEach(files) { file in
          let corners = file.id == files.last?.id ? trailingCorners : .round
          if let text = file.text, let summary = file.pasted {
            PastedTextCard(text: text, summary: summary, id: "pasted-\(file.id)", corners: corners)
          } else if file.isUnavailable || file.mediaHash != nil {
            TranscriptMediaFileChip(file: file, corners: corners, onOpen: onOpen)
          } else {
            chip(file, corners: corners)
          }
        }
      }
    }
    .scrollIndicators(.hidden)
    .defaultScrollAnchor(.trailing, for: .alignment)
    .frame(maxWidth: .infinity, alignment: .trailing)
  }

  @ViewBuilder private func chip(_ file: OpenCodeTranscriptFile, corners: UserSurfaceCorners) -> some View {
    let card = FileAttachmentCard(name: file.name, symbolName: file.symbolName) {
      Text(file.typeLabel)
    }
    .background(Color(.secondarySystemBackground), in: corners.shape(radius: TranscriptMetrics.cardCornerRadius))
    if let onOpen, let path = file.path {
      Button { onOpen(AgentFileReference(path: path)) } label: { card }
        .buttonStyle(.plain)
        .transcriptDragSource(
          .agentFile(file: AgentFileReference(path: path), mime: file.mime, displayName: file.name),
          cornerRadius: TranscriptMetrics.cardCornerRadius
        )
        .accessibilityLabel("Attached file \(file.name)")
        .accessibilityValue(file.typeLabel)
        .accessibilityHint("Opens the file")
    } else {
      card
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Attached file \(file.name)")
        .accessibilityValue(file.typeLabel)
    }
  }
}

/// Media and documents the agent pointed at, beneath the paragraph that names
/// them. Audio gets a full-width player (`InlineAudioCard`) and videos play in
/// place (`InlineVideoStack`); everything else keeps a compact card that opens
/// in the viewer.
///
/// In the transcript a file shows only once it's known to be there
/// (`MediaAvailability`): one that isn't takes no room.
struct AgentFileCards: View {
  let files: [AgentFileReference]
  var server: OpenCodeServer? = nil
  var directory: String? = nil
  let onOpen: (AgentFileReference) -> Void
  @Environment(\.inlineAudioPlayer) private var inlineAudioPlayer
  @Environment(\.inlineVideoPlayer) private var inlineVideoPlayer
  @Environment(\.mediaAvailability) private var availability
  @Environment(\.mediaFallbackPaths) private var fallbackPaths
  @State private var watch = AgentFileWatch()

  nonisolated enum Segment: Equatable, Identifiable, Sendable {
    case audio(AgentFileReference)
    case videos([InlineVideoItem])
    case strip([AgentFileReference])

    /// Its first file: more files joining it keep it the same view.
    var id: String {
      switch self {
      case let .audio(file): "audio:\(file.id)"
      case let .videos(items): "videos:\(items.first?.id ?? "")"
      case let .strip(files): "strip:\(files.first?.id ?? "")"
      }
    }
  }

  /// Preserves mention order: each audio file earns its own full-width row,
  /// videos named together share a stack, and the other files between them stay
  /// grouped in a horizontal strip. `resolved` is what's known of each file, by ID.
  nonisolated static func segments(
    for files: [AgentFileReference], inlineAudioEnabled: Bool, inlineVideoEnabled: Bool = false,
    resolved: [String: ResolvedMedia] = [:]
  ) -> [Segment] {
    var result: [Segment] = []
    for file in files {
      if file.kind == .audio, inlineAudioEnabled {
        result.append(.audio(file))
      } else if inlineVideoEnabled, playsInline(file, resolved: resolved[file.id]) {
        let item = InlineVideoItem(file: file, resolved: resolved[file.id])
        if case let .videos(items)? = result.last {
          result[result.count - 1] = .videos(items + [item])
        } else {
          result.append(.videos([item]))
        }
      } else if case let .strip(strip)? = result.last {
        result[result.count - 1] = .strip(strip + [file])
      } else {
        result.append(.strip([file]))
      }
    }
    return result
  }

  /// A video in a format the phone can't open keeps its card.
  nonisolated static func playsInline(_ file: AgentFileReference, resolved: ResolvedMedia?) -> Bool {
    file.kind == .video && !file.isNonPlayableVideoContainer && resolved?.isPlayable != false
  }

  /// Whether a file in `state` shows. With no answer it does only when it was
  /// seen before (`isRemembered`), which holds its place.
  nonisolated static func shows(_ state: MediaState, isRemembered: Bool) -> Bool {
    switch state {
    case .found, .deferredOutside, .deferredConstrained: true
    case .pending, .transient: isRemembered
    case .missing, .unready: false
    }
  }

  /// The files to show, in order, each once however it's named, and what's
  /// known of them.
  private func shown() -> (files: [AgentFileReference], resolved: [String: ResolvedMedia]) {
    guard let server, let availability else { return (files, [:]) }
    var shown: [AgentFileReference] = [], resolved: [String: ResolvedMedia] = [:], seen: Set<String> = []
    for file in files {
      let state = availability.state(for: file, server: server, directory: directory)
      let isRemembered = file.kind == .video
        && VideoPosterLoader.remembered(file, server: server, directory: directory)?.size != nil
      guard Self.shows(state, isRemembered: isRemembered) else { continue }
      let found = state.media?.reference ?? file
      guard seen.insert(found.target(in: directory)?.absolutePath ?? found.id).inserted else { continue }
      shown.append(file)
      resolved[file.id] = state.media
    }
    return (shown, resolved)
  }

  private struct Watched: Equatable {
    var files: [AgentFileReference]
    var server: String?
    var directory: String?
  }

  var body: some View {
    let (shown, resolved) = shown()
    let segments = Self.segments(
      for: shown, inlineAudioEnabled: server != nil && inlineAudioPlayer != nil,
      inlineVideoEnabled: server != nil && inlineVideoPlayer != nil, resolved: resolved
    )
    MediaStack(spacing: TranscriptMetrics.clustered) {
      ForEach(segments) { segment in
        switch segment {
        case let .audio(file):
          if let server, let inlineAudioPlayer {
            InlineAudioCard(file: file, server: server, directory: directory, controller: inlineAudioPlayer, onOpen: onOpen)
          }
        case let .videos(items):
          if let server, let inlineVideoPlayer {
            InlineVideoStack(
              items: items, server: server, directory: directory, controller: inlineVideoPlayer, onOpenFullscreen: onOpen
            )
          }
        case let .strip(files):
          fileStrip(files)
        }
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .background { AgentImageRowAnchor.Placement(anchor: watch.row) }
    .onMediaVisibilityChange { isVisible, isNear in
      watch.isVisible = isVisible
      watch.isNear = isNear
      follow()
    }
    // A block still streaming names more, and a cell comes to show another's.
    .onChange(of: Watched(files: files, server: server?.persistenceID, directory: directory)) { follow() }
  }

  private func follow() {
    guard let server, let availability else { return }
    watch.follow(files, in: availability, server: server, directory: directory, fallbackPaths: fallbackPaths)
  }

  private func fileStrip(_ stripFiles: [AgentFileReference]) -> some View {
    ScrollView(.horizontal) {
      HStack(spacing: TranscriptMetrics.clustered) {
        ForEach(stripFiles) { file in
          Button { onOpen(file) } label: {
            FileAttachmentCard(
              name: file.name,
              symbolName: file.symbolName,
              width: stripFiles.count == 1 ? 260 : 220,
              trailingSymbolName: file.kind.isTimeBased && !file.isNonPlayableVideoContainer ? "play.fill" : "chevron.right"
            ) {
              Text(file.typeLabel)
            }
            .frame(minHeight: 44)
            .background(Color(.secondarySystemBackground), in: .rect(cornerRadius: TranscriptMetrics.cardCornerRadius))
            .contentShape(.rect(cornerRadius: TranscriptMetrics.cardCornerRadius))
            .mediaZoomSource(id: file.zoomSourceID, cornerRadius: TranscriptMetrics.cardCornerRadius)
          }
          .buttonStyle(.plain)
          .transcriptDragSource(.agentFile(file: file), cornerRadius: TranscriptMetrics.cardCornerRadius)
          .accessibilityLabel("Open \(file.name)")
          .accessibilityValue(file.typeLabel)
          .accessibilityIdentifier("agent-file-card")
        }
      }
    }
    .scrollIndicators(.hidden)
    .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
    .frame(maxWidth: .infinity, alignment: .leading)
  }
}

/// Asks `MediaAvailability` about a block's files while it's near the screen,
/// and tells its row just before an answer changes what shows. Held in
/// `@State`, never observed.
final class AgentFileWatch {
  let row = AgentImageRowAnchor()
  /// What follows from an answer, once it's in.
  var didChange: () -> Void = {}
  var isVisible = false
  var isNear = false
  private var tokens: [AgentFileReference: UUID] = [:]
  private weak var availability: MediaAvailability?
  private var slots: [MediaAvailability.Slot] = []
  private var isObserving = false
  nonisolated deinit {}  // swiftlang/swift#88036; see ConnectionMonitor

  func follow(
    _ files: [AgentFileReference], in availability: MediaAvailability, server: OpenCodeServer, directory: String?,
    fallbackPaths: [String]
  ) {
    let wanted = isNear ? files : []
    let wantedFiles = Set(wanted)
    for (file, token) in tokens where !wantedFiles.contains(file) || self.availability !== availability {
      self.availability?.unwatch(token: token)
      tokens[file] = nil
    }
    self.availability = availability
    // The latest asked goes first, so the first named is asked last.
    for file in wanted.reversed() {
      let token = tokens[file] ?? UUID()
      tokens[file] = token
      availability.watch(
        file, server: server, directory: directory, fallbackPaths: fallbackPaths, isVisible: isVisible, token: token
      )
    }
    slots = wanted.map { availability.slot(for: $0, server: server, directory: directory) }
    observe()
  }

  /// An answer is heard as it's about to change a slot, before any view has it.
  private func observe() {
    guard !isObserving, !slots.isEmpty else { return }
    isObserving = true
    withObservationTracking {
      for slot in slots { _ = slot.state }
    } onChange: { [weak self] in
      MainActor.assumeIsolated { self?.row.revised() }
      Task { @MainActor [weak self] in
        self?.isObserving = false
        self?.observe()
        self?.didChange()
      }
    }
  }
}

/// A composer file: name, size, and upload progress, or a retry when the
/// upload failed.
struct ComposerFileChip: View {
  let file: ComposerFileAttachment
  let canRetry: Bool
  var cornerRadius: CGFloat = 22
  let onRetry: () -> Void

  /// The least height: larger text grows the chip rather than clipping it.
  static let height: CGFloat = 76
  static let width: CGFloat = 220

  var body: some View {
    let card = FileAttachmentCard(
      name: file.name,
      symbolName: AttachmentFileType.symbolName(name: file.name, mime: file.mime),
      width: Self.width,
      height: Self.height,
      detailLines: file.isFailed ? 2 : 1
    ) {
      switch file.status {
      case .uploading:
        VStack(alignment: .leading, spacing: 5) {
          Text("Uploading \(Self.percent(file.progress))")
            .monospacedDigit()
          ProgressView(value: file.progress)
            .progressViewStyle(.linear)
            .frame(maxWidth: 120)
        }
      case .uploaded:
        Text(Self.subtitle(file))
      case let .failed(message):
        Label(message, systemImage: canRetry ? "arrow.clockwise" : "exclamationmark.triangle")
          .labelStyle(.titleAndIcon)
          .foregroundStyle(.red)
      }
    }
    .background(Color(.secondarySystemFill), in: .rect(cornerRadius: cornerRadius, style: .continuous))

    if file.isFailed, canRetry {
      Button(action: onRetry) { card }
        .buttonStyle(.plain)
        .accessibilityLabel("Retry uploading \(file.name)")
        .accessibilityValue(statusDescription)
        .accessibilityIdentifier("pending-file-\(file.name)")
    } else {
      card
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("File attachment \(file.name)")
        .accessibilityValue(statusDescription)
        .accessibilityIdentifier("pending-file-\(file.name)")
    }
  }

  private var statusDescription: String {
    switch file.status {
    case .uploading: "Uploading, \(Self.percent(file.progress))"
    case .uploaded: Self.subtitle(file)
    case let .failed(message): message
    }
  }

  static func subtitle(_ file: ComposerFileAttachment) -> String {
    AttachmentFileType.subtitle(name: file.name, mime: file.mime, size: file.size)
  }

  static func percent(_ value: Double) -> String {
    value.formatted(.percent.precision(.fractionLength(0)))
  }
}
