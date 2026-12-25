import ComposableArchitecture
import Foundation
extension SessionFeature.State {
  /// The current text of an editable pending Pasted Text attachment, or nil
  /// once sent, removed, or waiting on a deferred send.
  func pendingPastedText(id: UUID) -> String? {
    guard !isWaitingForUploads else { return nil }
    let attachments = parkedComposer?.attachments ?? pendingAttachments
    return attachments.first { $0.id == id }?.pastedText
  }

  /// Whether a pending Pasted Text attachment is still in the draft and can
  /// accept an edit (false once sent, removed, or waiting on a deferred send).
  func canUpdatePastedText(id: UUID) -> Bool {
    pendingPastedText(id: id) != nil
  }
}

extension SessionFeature {

  private func appendAttachments(_ attachments: [OpenCodeOutgoingAttachment], to state: inout State, haptic: Bool = true) -> Effect<Action> {
    guard !attachments.isEmpty else { return .none }
    if var parked = state.parkedComposer {
      parked.attachments.append(contentsOf: attachments)
      state.parkedComposer = parked
      return .none
    }
    guard state.takesPasteAttachments else { return .none }
    state.pendingAttachments.append(contentsOf: attachments)
    if haptic { haptics.play(.selection) }
    return .none
  }

  /// Sends a pending Pasted Text edit and verifies the store applied it.
  /// Returns `false` when the attachment is gone, waiting on uploads, or a
  /// popped scoped child store dropped the action (its cached state still
  /// holds `id`, whereas every accepted change removes or replaces `id`).
  @MainActor
  static func applyPastedTextEdit(id: UUID, text: String, to store: StoreOf<SessionFeature>) -> Bool {
    guard let current = store.state.pendingPastedText(id: id) else { return false }
    let normalized = PastedText.normalizeLineEndings(text)
    let normalizedCurrent = PastedText.normalizeLineEndings(current)
    if normalized.utf8.elementsEqual(normalizedCurrent.utf8) {
      return true
    }
    _ = store.send(.pastedTextUpdated(id: id, text: text))
    let attachments = store.parkedComposer?.attachments ?? store.pendingAttachments
    return !attachments.contains { $0.id == id }
  }

  private func updatePastedText(id: UUID, text: String, in state: inout State) -> Effect<Action> {
    guard state.canUpdatePastedText(id: id) else { return .none }
    let attachments = state.parkedComposer?.attachments ?? state.pendingAttachments
    guard let index = attachments.firstIndex(where: { $0.id == id }),
          let currentText = attachments[index].pastedText else { return .none }
    let normalized = PastedText.normalizeLineEndings(text)
    let normalizedCurrent = PastedText.normalizeLineEndings(currentText)
    guard !normalized.utf8.elementsEqual(normalizedCurrent.utf8) else { return .none }
    if state.undoSnapshot?.attachmentIDs.contains(id) == true {
      state.undoSnapshot = nil
    }
    if normalized.isEmpty {
      if var parked = state.parkedComposer {
        parked.attachments.remove(at: index)
        state.parkedComposer = parked
      } else {
        state.pendingAttachments.remove(at: index)
      }
      return .none
    }
    // Mint a fresh ID so persisted attachment blobs stay immutable across
    // manifest commits, and rebuild to refresh the summary and clear any stale
    // `mediaHash` or `byteCount` from an undone/restored message.
    let updated = PastedText.attachment(normalized, id: uuid())
    if var parked = state.parkedComposer {
      parked.attachments[index] = updated
      state.parkedComposer = parked
    } else {
      state.pendingAttachments[index] = updated
    }
    return .none
  }

  /// Attachments, uploads, and Location.
  func reduceAttachments(_ state: inout State, _ action: Action, _ passes: inout Bool) -> Effect<Action> {
    switch action {
    case let .composerAttachments(.attachmentAdded(attachment)):
      return appendAttachments([attachment], to: &state)

    case let .composerAttachments(.attachmentLanded(attachment)):
      return appendAttachments([attachment], to: &state, haptic: false)

    case let .composerAttachments(.pastedTextUpdated(id, text)):
      return updatePastedText(id: id, text: text, in: &state)

    case let .composerAttachments(.drawingAdded(attachment, identity)):
      guard state.taskIdentity == identity, state.takesPasteAttachments else { return .none }
      return appendAttachments([attachment], to: &state)

    case let .composerAttachments(.inlineFileLoaded(attachment, identity)):
      guard state.taskIdentity == identity else { return .none }
      return appendAttachments([attachment], to: &state)

    case .composerAttachments(.attachmentRemoved),
         .composerAttachments(.locationTapped),
         .composerAttachments(.locationResponse(.failure)),
         .composerAttachments(.locationRemoved),
         .composerAttachments(.locationErrorDismissed),
         .composerAttachments(.locationSettingsTapped):
      return .none

    case let .composerAttachments(.filesStaged(files)):
      var effects: [Effect<Action>] = []
      var staged = false
      for file in files {
        // Like desktop, media the model reads natively travels inline.
        if file.mime == AttachmentFileType.pdfMime, file.size <= AttachmentFileType.maxInlineBytes,
           state.currentModelReads("pdf") {
          effects.append(
            ComposerAttachmentsFeature.readInlineFile(file, from: state.taskIdentity)
              .map(Action.composerAttachments)
          )
          continue
        }
        if var parked = state.parkedComposer {
          parked.files.append(ComposerFileAttachment(file))
          state.parkedComposer = parked
        } else {
          state.pendingFiles.append(ComposerFileAttachment(file))
        }
        effects.append(upload(file.id, in: &state))
        staged = true
      }
      // An inline file ticks as `inlineFileLoaded` when its bytes are read.
      if staged { haptics.play(.selection) }
      return .merge(effects)

    case .composerAttachments(.queuedUploadsStarted):
      let ids = state.unstartedUploadIDs
      state.unstartedUploadIDs = []
      return .merge(ids.map { upload($0, in: &state) })

    case let .composerAttachments(.fileUploadProgress(id, sent)):
      updateFile(id, in: &state) { file in
        guard file.isUploading else { return }
        file.status = .uploading(sent: sent)
      }
      return .none

    case let .composerAttachments(.fileUploadFinished(id, .success(path))):
      updateFile(id, in: &state) { $0.status = .uploaded(path: path) }
      return sendIfUploadsFinished(&state)

    case let .composerAttachments(.fileUploadFinished(id, .failure(error))):
      if error.isUnsupported {
        let serverID = state.server.persistenceID
        if !state.uploadUnsupportedServerIDs.contains(serverID) {
          state.$uploadUnsupportedServerIDs.withLock { _ = $0.insert(serverID) }
        }
      }
      updateFile(id, in: &state) { file in
        file.status = .failed(error.isUnsupported ? "Server doesn’t support files" : "Couldn’t upload")
      }
      if state.pendingFiles.contains(where: { $0.id == id })
          || state.parkedComposer?.files.contains(where: { $0.id == id }) == true {
        state.sendAfterUploads = nil
        forgetSharedSend(&state)
      }
      haptics.play(.error)
      return .none

    case let .composerAttachments(.fileRetryTapped(id)):
      guard state.supportsFileUploads,
            let file = (state.pendingFiles + (state.parkedComposer?.files ?? [])).first(where: { $0.id == id }),
            file.isFailed else { return .none }
      haptics.play(.tap)
      return upload(id, in: &state)

    case .composerAttachments(.locationResponse(.success)):
      // Asked for the message: it waits there while the bar answers.
      if state.parkedComposer != nil, let found = state.pendingLocation {
        state.parkedComposer?.location = found
        state.pendingLocation = nil
      }
      return .none

    case let .composerAttachments(.fileRemoved(id)):
      guard let index = state.pendingFiles.firstIndex(where: { $0.id == id }) else { return .none }
      let file = state.pendingFiles.remove(at: index)
      return .merge(
        ComposerAttachmentsFeature.cancelUpload(id, discardURL: file.localURL)
          .map(Action.composerAttachments),
        sendIfUploadsFinished(&state)
      )

    default:
      passes = true
      return .none
    }
  }
}
