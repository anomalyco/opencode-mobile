import Dependencies
import Foundation

nonisolated extension OpenCodeClient {
  @concurrent
  static func requestSendPrompt(
    _ server: OpenCodeServer,
    sessionID: String,
    text: String,
    attachments: [OpenCodeOutgoingAttachment],
    files: [OpenCodeFileReference],
    messageID: String,
    delivery: OpenCodeDelivery
  ) async throws(OpenCodeClientError) -> Void {
    try await postPrompt(
      server,
      sessionID: sessionID,
      messageID: messageID,
      text: text,
      attachments: attachments,
      files: files,
      delivery: delivery
    )
  }

  @concurrent
  static func requestSendDeliveredPrompt(
    _ server: OpenCodeServer,
    sessionID: String,
    text: String,
    delivery: OpenCodeDelivery?
  ) async throws(OpenCodeClientError) -> String {
    let messageID = PromptMessageID.current ?? ServerIDClient.currentMessageID()
    try await postPrompt(server, sessionID: sessionID, messageID: messageID, text: text, delivery: delivery)
    return messageID
  }

  @concurrent
  private static func postPrompt(
    _ server: OpenCodeServer,
    sessionID: String,
    messageID: String,
    text: String,
    attachments: [OpenCodeOutgoingAttachment] = [],
    files: [OpenCodeFileReference] = [],
    delivery: OpenCodeDelivery?
  ) async throws(OpenCodeClientError) {
    let body = try encodedBody(promptBody(
      messageID: messageID, text: text, attachments: attachments, files: files, delivery: delivery,
      page: PromptPageContext.current, callbackURL: PromptNotification.callbackURL,
      mentions: PromptAutocompleteMentions.current, quotes: PromptQuotes.current
    ), describing: "message")
    // The server admits a message ID once (first admission wins), so a retry
    // after a lost response can't make a second copy.
    _ = try await perform(
      path: "/api/session/\(sessionID)/prompt", method: "POST", body: body, timeout: 30,
      idempotency: .idempotent, server: server
    )
  }

  /// The model answers in one reply, so this waits as long as a long answer
  /// takes. Sent once: a retry is another model call.
  @concurrent
  static func requestGenerate(
    _ server: OpenCodeServer,
    sessionID: String,
    prompt: OpenCodeGeneration
  ) async throws(OpenCodeClientError) -> String {
    struct Body: Encodable {
      var prompt: String
      var files: [PromptBody.File]?
      var skills: [OpenCodeSkillMention]?
    }
    struct Reply: Decodable, Sendable { var text: String }
    let input = promptBody(
      messageID: "", text: prompt.text, attachments: prompt.attachments, files: [], delivery: nil,
      mentions: prompt.mentions, quotes: prompt.quotes
    )
    let body = try encodedBody(Body(prompt: input.text, files: input.files, skills: input.skills), describing: "question")
    let payload: DataPayload<Reply> = try await request(
      path: "/api/session/\(sessionID)/generate", method: "POST", body: body, timeout: 120, retry: .once, server: server
    )
    return payload.data.text
  }

  /// The prompt admission body (see `PromptBody`).
  nonisolated static func promptBody(
    messageID: String,
    text: String,
    attachments: [OpenCodeOutgoingAttachment],
    files: [OpenCodeFileReference],
    delivery: OpenCodeDelivery?,
    page: OpenCodePageContext? = nil,
    callbackURL: URL? = nil,
    mentions: OpenCodeAutocompleteMentions? = nil,
    quotes: [OpenCodeQuote] = []
  ) -> PromptBody {
    let page = page?.bounded
    let transcript = attachments.first { $0.voiceTranscript != nil }?.voiceTranscript
    var modelText = text
    if let transcript, !transcript.isEmpty, text.hasSuffix(transcript) {
      modelText = String(text.dropLast(transcript.count)).trimmingCharacters(in: .whitespacesAndNewlines)
    }
    let attachmentFiles = attachments.map { PromptBody.File(uri: $0.promptURI, name: $0.name) }
    let mentionFiles = (mentions?.files ?? []).map {
      PromptBody.File(uri: $0.uri, name: $0.name, description: $0.description, mention: $0.mention)
    }
    let combinedFiles = attachmentFiles + mentionFiles
    let agents = mentions?.agents.isEmpty == false ? mentions?.agents : nil
    let skills = mentions?.skills.isEmpty == false ? mentions?.skills : nil
    return PromptBody(
      id: messageID,
      text: OpenCodePromptPresentation.modelText(modelText, files: files, page: page, quotes: quotes),
      files: combinedFiles.isEmpty ? nil : combinedFiles,
      agents: agents,
      skills: skills,
      delivery: delivery?.rawValue,
      metadata: .init(text: text, files: files, page: page, callbackURL: callbackURL, quotes: quotes, hasVoice: transcript != nil)
    )
  }

  /// The prompt admission body. Absent files, delivery, and metadata are
  /// omitted. Path attachments follow desktop's wire format
  /// (packages/app/src/composer/submit.ts `sendPrompt`): reference lines in
  /// `text`, with `displayText`, `comments`, and `attachments` metadata that
  /// lets every client render chips instead of the raw lines.
  nonisolated struct PromptBody: Encodable, Sendable {
    struct File: Encodable, Sendable {
      var uri: String
      var name: String?
      var description: String?
      var mention: OpenCodeMention?
    }
    struct Metadata: Encodable, Sendable {
      struct Notification: Encodable, Sendable { var callbackURL: String }
      /// The page a message was sent from in the in-app browser. Its visible
      /// text travels in `text` as a `<page>` block; clients read this to
      /// strip the block and show the user's words.
      struct Page: Encodable, Sendable {
        var url: String
        var title: String
        var selection: String?
        var scroll: Double?
      }
      struct Comment: Encodable, Sendable {
        var type: String
        var text: String
        var comment: String?
      }
      var displayText: String?
      var voice: Bool?
      /// Desktop only reads `displayText` when `comments` is an array.
      var comments: [Comment]?
      var attachments: [OpenCodeFileReference]?
      /// Read by the server's notify plugin: POSTs here when this run ends.
      var notification: Notification?
      var page: Page?

      /// Nil when there is nothing to say, so plain prompts carry no metadata.
      init?(
        text: String,
        files: [OpenCodeFileReference],
        page: OpenCodePageContext? = nil,
        callbackURL: URL?,
        quotes: [OpenCodeQuote] = [],
        hasVoice: Bool = false
      ) {
        guard !files.isEmpty || page != nil || !quotes.isEmpty || callbackURL != nil || hasVoice else { return nil }
        if hasVoice { voice = true }
        if !files.isEmpty || page != nil || !quotes.isEmpty || hasVoice {
          displayText = text
          comments = quotes.map {
            Comment(type: "quote", text: $0.text, comment: $0.comment?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty)
          }
        }
        if !files.isEmpty { attachments = files }
        if let page {
          self.page = Page(url: page.url.absoluteString, title: page.title, selection: page.selection, scroll: page.scroll)
        }
        notification = callbackURL.map { Notification(callbackURL: $0.absoluteString) }
      }
    }
    var id: String
    var text: String
    var files: [File]?
    var agents: [OpenCodeAgentMention]?
    var skills: [OpenCodeSkillMention]?
    var delivery: String?
    var metadata: Metadata?
  }

  @concurrent
  static func requestPendingInputs(
    _ server: OpenCodeServer,
    sessionID: String
  ) async throws(OpenCodeClientError) -> [OpenCodePendingInput] {
    let payload: PendingInputsPayload = try await request(
      path: "/api/session/\(sessionID)/inbox",
      server: server
    )
    return pendingInputRows(from: payload)
  }

  @concurrent
  static func requestSetPendingInputDelivery(
    _ server: OpenCodeServer,
    sessionID: String,
    inputID: String,
    delivery: OpenCodeDelivery
  ) async throws(OpenCodeClientError) {
    struct Body: Encodable { var delivery: String }
    // Not repeatable: V2 changes the row only from the other delivery, so a
    // change that landed answers a repeat with 409, as does a row promoted
    // meanwhile. It's resent only when it provably never left; after an
    // ambiguous failure the inbox says whether it took.
    do throws(OpenCodeClientError) {
      _ = try await perform(
        path: "/api/session/\(sessionID)/inbox/\(inputID)",
        method: "PATCH",
        body: encodedBody(Body(delivery: delivery.rawValue)),
        idempotency: .unsafe,
        server: server
      )
    } catch {
      guard error.mayHaveReachedServer || error.statusCode == 409,
            let inbox = try? await requestPendingInputs(server, sessionID: sessionID),
            inbox.contains(where: { $0.id == inputID && $0.delivery == delivery })
      else { throw error }
      // It's pending with the delivery asked for: the change took (or was
      // already so). Anything else, a promoted row included, stays a failure.
    }
  }

  @concurrent
  static func requestCancelPendingInput(
    _ server: OpenCodeServer,
    sessionID: String,
    inputID: String
  ) async throws(OpenCodeClientError) {
    // V2 answers 204 for an item that's no longer pending, so a repeat after
    // a lost response can't fail or act twice.
    _ = try await perform(path: "/api/session/\(sessionID)/inbox/\(inputID)", method: "DELETE", idempotency: .idempotent, server: server)
  }

  static func pendingInputRows(from payload: PendingInputsPayload) -> [OpenCodePendingInput] {
    payload.data.compactMap { item in
      if item.type == "move" { return nil }
      let source = item.payload
      if item.type == "synthetic" {
        guard let notice = syntheticNotice(id: item.id, description: source?.description, metadata: source?.metadata) else { return nil }
        return OpenCodePendingInput(id: item.id, text: "", notice: notice)
      }
      let files = OpenCodePromptPresentation.files(in: source?.metadata)
      return OpenCodePendingInput(
        id: item.id,
        text: OpenCodePromptPresentation.displayText(source?.text ?? "", files: files, metadata: source?.metadata)
          .trimmingCharacters(in: .whitespacesAndNewlines),
        isCompaction: item.type == "compaction",
        delivery: item.delivery.flatMap(OpenCodeDelivery.init(rawValue:)) ?? .steer,
        files: files,
        quotes: OpenCodePromptPresentation.quotes(in: source?.metadata),
        source: OpenCodePromptSource(text: source?.text, metadata: source?.metadata),
        inlineFiles: FilePayload.attachedFiles(source?.files ?? [], messageID: item.id),
        images: FilePayload.attachedImages(source?.files ?? [], messageID: item.id)
      )
    }
  }
}
