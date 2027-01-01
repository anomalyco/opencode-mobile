import Foundation

nonisolated struct OpenCodePermissionRequest: Equatable, Identifiable, Decodable, Sendable {
  /// The tool call that asked, when a tool did.
  struct Source: Equatable, Decodable, Sendable {
    var messageID: String
    var id: String
  }

  struct FilePreview: Equatable, Sendable {
    var file: String
    var patch: String
  }

  var id: String
  var sessionID: String
  // What the parsed fields below come from never changes after init.
  let action: String
  let resources: [String]
  var save: [String]?
  let metadata: [String: OpenCodeJSONValue]?
  var source: Source?
  /// Why the server asks, as a permission policy hook gave it.
  let message: String?
  /// What a `handoff` would pass from a side thread to the main agent.
  let handoffMessage: String?
  /// Every edited file's unified diff (`metadata.files`), in the server's order.
  let filePreviews: [FilePreview]
  let detail: OpenCodePermissionDetail?
  /// Set when approval is a standing grant for an automation, beside what
  /// `detail` says it covers.
  let automation: OpenCodePermissionAutomation?

  init(
    id: String,
    sessionID: String,
    action: String,
    resources: [String],
    save: [String]? = nil,
    metadata: [String: OpenCodeJSONValue]? = nil,
    source: Source? = nil,
    message: String? = nil
  ) {
    self.id = id
    self.sessionID = sessionID
    self.action = action
    self.resources = resources
    self.save = save
    self.metadata = metadata
    self.source = source
    self.message = message?.permissionText
    let fields = metadata ?? [:]
    handoffMessage = action == "handoff" ? fields.permissionText("message") : nil
    filePreviews = FilePreview.parse(resources: resources, metadata: fields)
    detail = OpenCodePermissionDetail.parse(action: action, resources: resources, metadata: fields)
    automation = OpenCodePermissionAutomation.parse(metadata: fields)
  }

  private enum CodingKeys: String, CodingKey {
    case id, sessionID, action, resources, save, metadata, source, message
  }

  init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    self.init(
      id: try container.decode(String.self, forKey: .id),
      sessionID: try container.decode(String.self, forKey: .sessionID),
      action: try container.decode(String.self, forKey: .action),
      resources: try container.decode([String].self, forKey: .resources),
      save: try container.decodeIfPresent([String].self, forKey: .save),
      metadata: try container.decodeIfPresent([String: OpenCodeJSONValue].self, forKey: .metadata),
      source: try container.decodeIfPresent(Source.self, forKey: .source),
      // A message that isn't text never costs the request itself.
      message: try? container.decodeIfPresent(String.self, forKey: .message)
    )
  }

  /// The first of `filePreviews`.
  var filePreview: (file: String, patch: String)? {
    filePreviews.first.map { ($0.file, $0.patch) }
  }
}
nonisolated enum OpenCodePermissionReply: String, Encodable, Equatable, Sendable {
  case once
  case always
  case reject
}

/// A saved permission rule returned by `GET /api/permission/saved`.
nonisolated struct OpenCodeSavedPermission: Equatable, Identifiable, Decodable, Sendable {
  var id: String
  var projectID: String
  var action: String
  var resource: String
}

/// A question the agent asked through the question tool, as its transcript
/// row shows it. Pending questions arrive as forms.
nonisolated struct OpenCodePendingRequests: Equatable, Sendable {
  var permissions: [OpenCodePermissionRequest]
  var forms: [OpenCodeFormRequest] = []
}

/// Who sent a user-role message when an agent did rather than the person
/// at a keyboard: another session's agent (the internal plugin's cross-session
/// prompts carry `metadata["anomaly.session"].originSessionID`) or the parent
/// session's agent spawning a subagent. Voice delegations are told by their
/// text (`VoiceHandoff.parse`).
nonisolated struct OpenCodePendingInput: Equatable, Identifiable, Sendable {
  var id: String
  var text: String
  /// Compaction barriers queue like input but carry no prompt of their own.
  var isCompaction: Bool = false
  /// Synthetic instructions are not user prompts. Never show their
  /// model-facing text as a chat bubble: the transcript folds this notice
  /// into the active turn's Used N group, as it will once delivered.
  var notice: OpenCodeTranscriptItem? = nil
  var delivery: OpenCodeDelivery = .steer
  /// Path attachments from `metadata.attachments`; `text` excludes their reference lines.
  var files: [OpenCodeFileReference] = []
  /// Quotes from `metadata.comments`; `text` excludes their blocks.
  var quotes: [OpenCodeQuote] = []
  /// Set when an agent sent it.
  var source: OpenCodePromptSource? = nil
  /// Inline files that aren't images: chips, and Pasted Text cards.
  var inlineFiles: [OpenCodeTranscriptFile] = []
  /// Attached images from the inbox payload (inline base64, `media:<hash>`, or unavailable placeholder).
  var images: [OpenCodeImageAttachment] = []
}

/// Client presentation for an admitted input. Local outgoing images take
/// precedence while in flight; otherwise inbox images are shown.
nonisolated struct OpenCodeQueuedInput: Equatable, Identifiable, Sendable {
  var input: OpenCodePendingInput
  var images: [OpenCodeImageAttachment]

  init(input: OpenCodePendingInput, images: [OpenCodeImageAttachment]? = nil) {
    self.input = input
    self.images = images ?? input.images
  }

  var id: String { input.id }
  var files: [OpenCodeFileReference] { input.files }
  var text: String { input.text }
  var isCompaction: Bool { input.isCompaction }
  var notice: OpenCodeTranscriptItem? { input.notice }
  var delivery: OpenCodeDelivery { input.delivery }
  /// A plain message waiting for the response to finish; everything else
  /// pending (steering, compaction, notices) shows in the transcript.
  var waitsInQueuedPill: Bool { !isCompaction && notice == nil && delivery == .queue }
}
