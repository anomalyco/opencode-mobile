import Foundation

/// How the delegator's tools write their results.
extension VoiceDelegatorWorkspace {
  static func requests(_ pending: OpenCodePendingRequests, in session: OpenCodeSession) -> [String: Any] {
    [
      "session": session.title,
      "permissions": pending.permissions.map { ["request_id": $0.id, "action": $0.action, "resources": $0.resources] as [String: Any] },
      "questions": pending.forms.map { form in
        [
          "form_id": form.id,
          "title": form.title,
          "fields": form.fields.map { field in
            var item: [String: Any] = ["key": field.key, "type": field.type.rawValue]
            if let title = field.title { item["title"] = title }
            if let description = field.description { item["description"] = description }
            if let options = field.options { item["options"] = options.map { ["value": $0.value, "label": $0.label] } }
            if field.required == true { item["required"] = true }
            return item
          },
        ] as [String: Any]
      },
    ]
  }

  static func folder(_ directory: String) -> String {
    URL(fileURLWithPath: directory).lastPathComponent
  }

  /// A prompt whose sending ended in doubt may still arrive: the delegator
  /// hears that, with its ID, so it checks before sending it again.
  static func addUnconfirmed(_ error: OpenCodeClientError, to result: inout [String: Any], key: String = "error") {
    guard let id = error.unconfirmedPromptID else { return }
    result[key] = error.message + " Check with read_session before sending it again."
    result["may_have_arrived"] = true
    result["message_id"] = id
  }

  static func json(_ value: Any) -> String {
    guard let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]) else { return "{}" }
    return String(decoding: data, as: UTF8.self)
  }
}
