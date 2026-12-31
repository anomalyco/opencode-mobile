import Foundation

/// One message of the server's push contract (`specs/v2/push.md` in the opencode repo).
/// Every key except `v` and `type` is optional, and unknown keys are ignored.
nonisolated struct PushMessage: Codable, Equatable, Sendable {
  var version: Int
  var type: String
  var id: String? = nil
  var time: Int64 = 0
  var sessionID: String? = nil
  var directory: String? = nil
  var title: String? = nil
  var body: String? = nil
  /// A `clear`'s notifications to remove.
  var ids: [String] = []
  var permission: Permission? = nil
  var form: Form? = nil
  var turn: Turn? = nil

  struct Permission: Codable, Equatable, Sendable {
    var requestID: String
    var replySessionID: String
    /// Missing when the server had to cut the request down to its ids.
    var action: String? = nil
    var resources: [String] = []
    /// How many resources the request has, when `resources` were left out.
    var resourceCount: Int? = nil
    var decisions: [String] = []
    var truncated: Bool = false
  }

  struct Option: Codable, Equatable, Sendable {
    var label: String
    var value: String? = nil
    var description: String? = nil
  }

  struct Field: Codable, Equatable, Sendable {
    var key: String
    var type: String
    var title: String? = nil
    var description: String? = nil
    var custom: Bool = false
    var options: [Option] = []
  }

  struct Form: Codable, Equatable, Sendable {
    var formID: String
    var replySessionID: String
    var fieldCount: Int = 0
    var inlineReply: Bool = false
    var fields: [Field] = []
  }

  struct Turn: Codable, Equatable, Sendable {
    var outcome: String
    var text: String? = nil
    var errorType: String? = nil
    var errorMessage: String? = nil
    var retryAfterMs: Int64? = nil
    /// How many background jobs of each kind are still running.
    var background: [String: Int] = [:]
  }

  /// The per-server identity key used for replacement and clears.
  func ledgerKey(ref: String) -> String {
    "\(ref):\(id ?? sessionID ?? type)"
  }

  /// Nil when `text` isn't a push message at all.
  static func parse(_ text: String) -> PushMessage? {
    guard let data = text.data(using: .utf8),
          let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
          let type = string(root, "type"),
          let version = int(root, "v") else { return nil }
    let payload = root["data"] as? [String: Any]
    let rawSession = string(root, "sessionID")
    let sessionID = rawSession.flatMap { NotificationCrypto.isValid(sessionID: $0) ? $0 : nil }
    return PushMessage(
      version: version,
      type: type,
      id: string(root, "id"),
      time: int64(root, "time") ?? 0,
      sessionID: sessionID,
      directory: string(root, "directory"),
      title: string(root, "title"),
      body: string(root, "body"),
      ids: strings(root, "ids"),
      permission: type == "permission" ? payload.flatMap(parsePermission) : nil,
      form: type == "form" ? payload.flatMap(parseForm) : nil,
      turn: type == "turn" ? payload.flatMap(parseTurn) : nil
    )
  }

  private static func parsePermission(_ data: [String: Any]) -> Permission? {
    guard let requestID = string(data, "requestID"),
          let replySessionID = string(data, "replySessionID"),
          NotificationCrypto.isValid(sessionID: replySessionID) else { return nil }
    return Permission(
      requestID: requestID,
      replySessionID: replySessionID,
      action: string(data, "action"),
      resources: strings(data, "resources"),
      resourceCount: int(data, "resourceCount"),
      decisions: strings(data, "decisions"),
      truncated: bool(data, "truncated")
    )
  }

  private static func parseForm(_ data: [String: Any]) -> Form? {
    guard let formID = string(data, "formID"),
          let replySessionID = string(data, "replySessionID"),
          NotificationCrypto.isValid(sessionID: replySessionID) else { return nil }
    var fields: [Field] = []
    if let rawFields = data["fields"] as? [Any] {
      for element in rawFields {
        guard let field = element as? [String: Any],
              let key = string(field, "key"),
              let type = string(field, "type") else { continue }
        var options: [Option] = []
        if let rawOptions = field["options"] as? [Any] {
          for item in rawOptions {
            guard let option = item as? [String: Any],
                  let label = string(option, "label") else { continue }
            options.append(Option(label: label, value: string(option, "value"), description: string(option, "description")))
          }
        }
        fields.append(Field(
          key: key,
          type: type,
          title: string(field, "title"),
          description: string(field, "description"),
          custom: bool(field, "custom"),
          options: options
        ))
      }
    }
    return Form(
      formID: formID,
      replySessionID: replySessionID,
      fieldCount: int(data, "fieldCount") ?? fields.count,
      inlineReply: bool(data, "inlineReply"),
      fields: fields
    )
  }

  private static func parseTurn(_ data: [String: Any]) -> Turn? {
    guard let outcome = string(data, "outcome") else { return nil }
    let error = data["error"] as? [String: Any]
    var background: [String: Int] = [:]
    if let rawBackground = data["background"] as? [String: Any] {
      for (kind, value) in rawBackground {
        if let count = intValue(value), count > 0 {
          background[kind] = count
        }
      }
    }
    return Turn(
      outcome: outcome,
      text: string(data, "text"),
      errorType: error.flatMap { string($0, "type") },
      errorMessage: error.flatMap { string($0, "message") },
      retryAfterMs: error.flatMap { int64($0, "retryAfterMs") },
      background: background
    )
  }

  private static func string(_ object: [String: Any], _ key: String) -> String? {
    object[key] as? String
  }

  private static func strings(_ object: [String: Any], _ key: String) -> [String] {
    guard let array = object[key] as? [Any] else { return [] }
    var result: [String] = []
    for item in array {
      if let value = item as? String { result.append(value) }
    }
    return result
  }

  private static func int(_ object: [String: Any], _ key: String) -> Int? {
    object[key].flatMap(intValue)
  }

  private static func intValue(_ value: Any) -> Int? {
    guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
    let double = number.doubleValue
    guard double.isFinite, double.rounded(.towardZero) == double else { return nil }
    return Int(exactly: number.int64Value)
  }

  private static func int64(_ object: [String: Any], _ key: String) -> Int64? {
    guard let number = object[key] as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
    let double = number.doubleValue
    guard double.isFinite, double.rounded(.towardZero) == double else { return nil }
    return number.int64Value
  }

  private static func bool(_ object: [String: Any], _ key: String) -> Bool {
    guard let number = object[key] as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return false }
    return number.boolValue
  }
}
