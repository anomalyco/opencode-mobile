import Dependencies
import SwiftUI

/// Non-image `media:<hash>` or unavailable file chip in `TranscriptFileChips`.
struct TranscriptMediaFileChip: View {
  let file: OpenCodeTranscriptFile
  let corners: UserSurfaceCorners
  var onOpen: ((AgentFileReference) -> Void)? = nil

  @Environment(\.transcriptDragContext) private var dragContext
  @State private var loadedText: (text: String, summary: PastedTextSummary)?
  @State private var unavailable = false

  private var isUnavailable: Bool {
    file.isUnavailable || unavailable || MediaReferenceResolver.isUnavailable(file: file, server: dragContext.server)
  }

  var body: some View {
    if let loaded = loadedText {
      PastedTextCard(text: loaded.text, summary: loaded.summary, id: "pasted-\(file.id)", corners: corners)
    } else {
      let symbol = isUnavailable ? "exclamationmark.triangle" : file.symbolName
      let label = isUnavailable ? "Media unavailable" : file.typeLabel
      // As in `ToolImageMosaicTile`: the task runs with this body's dependencies.
      let dependencies = withEscapedDependencies { $0 }
      let card = FileAttachmentCard(name: file.name, symbolName: symbol) {
        Text(label)
      }
      .background(Color(.secondarySystemBackground), in: corners.shape(radius: TranscriptMetrics.cardCornerRadius))
      Group {
        if !isUnavailable, let reference = file.movieReference, let onOpen {
          Button { onOpen(reference) } label: {
            card.mediaZoomSource(id: reference.zoomSourceID, cornerRadius: TranscriptMetrics.cardCornerRadius)
          }
          .buttonStyle(.plain)
          .accessibilityHint("Opens the file")
        } else {
          card.accessibilityElement(children: .ignore)
        }
      }
      .accessibilityLabel("Attached file \(file.name)")
      .accessibilityValue(label)
      .accessibilityIdentifier(isUnavailable ? "media-unavailable" : "attached-file-\(file.name)")
      .task(id: "\(dragContext.server?.persistenceID ?? "")|\(file.mediaHash ?? "")") {
        await dependencies.yield {
          guard !file.isUnavailable, let hash = file.mediaHash else { return }
          // Only plain text shows its bytes; any other file only asks whether
          // the server still has it, so a PDF's megabytes never download.
          guard PastedText.isText(mime: file.mime) else {
            guard let server = dragContext.server else { return }
            if await MediaReferenceResolver.probe(server: server, hash: hash) == .unavailable { unavailable = true }
            return
          }
          if let data = MediaReferenceResolver.cachedData(hash) {
            await showText(data)
            return
          }
          guard let server = dragContext.server else { return }
          switch await MediaReferenceResolver.loadData(server: server, hash: hash) {
          case let .loaded(data):
            await showText(data)
          case .unavailable:
            unavailable = true
          case .failed:
            break
          }
        }
      }
    }
  }

  private func showText(_ data: Data) async {
    guard let loaded = await MediaReferenceResolver.pastedText(mime: file.mime, data: data), !Task.isCancelled else { return }
    loadedText = loaded
  }
}
