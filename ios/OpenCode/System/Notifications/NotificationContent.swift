import CryptoKit
import Foundation
import UserNotifications

/// Reconstruct from authenticated fields only, never from clear routing siblings.
nonisolated enum NotificationContent {
  static let placeholderTitle = "OpenCode"
  static let placeholderBody = "New activity"

  enum ActionID {
    static let allow = "opencode.action.allow"
    static let alwaysAllow = "opencode.action.alwaysAllow"
    static let deny = "opencode.action.deny"
    static let answer = "opencode.action.answer"
    static let reply = "opencode.action.reply"
    static let open = "opencode.action.open"
  }

  enum CategoryID {
    static let permissionPrefix = "opencode.permission."
    static let questionReply = "opencode.question.reply"
    static let turnReply = "opencode.turn.reply"
    static let open = "opencode.open"

    static func permission(allow: Bool, always: Bool, deny: Bool) -> String {
      var parts: [String] = []
      if allow { parts.append("allow") }
      if always { parts.append("always") }
      if deny { parts.append("deny") }
      return parts.isEmpty ? "" : permissionPrefix + parts.joined(separator: ".")
    }

    static func `for`(_ shown: PushShown) -> String {
      switch shown.kind {
      case .permission:
        if shown.actions == [.open] { return open }
        return permission(
          allow: shown.actions.contains(.allow),
          always: shown.actions.contains(.alwaysAllow),
          deny: shown.actions.contains(.deny)
        )
      case .question:
        return shown.actions.contains(.answerTyped) ? questionReply : open
      case .finished, .failed:
        return shown.actions.contains(.replyToSession) ? turnReply : ""
      case .other:
        return ""
      }
    }

    static func isNeedsInput(_ identifier: String) -> Bool? {
      if identifier.hasPrefix(permissionPrefix) || identifier == questionReply || identifier == open {
        return true
      }
      if identifier == turnReply { return false }
      return nil
    }
  }

  struct Verified: Equatable, Sendable {
    var ref: String
    var box: String
    var message: PushMessage
  }

  /// The v2 fields as they arrived, not yet authenticated.
  struct Envelope: Equatable, Sendable {
    var ref: String
    var box: String

    init(ref: String, box: String) {
      self.ref = ref
      self.box = box
    }

    init?(_ userInfo: [AnyHashable: Any]) {
      guard let envelope = userInfo["opencode"] as? [String: Any],
            let number = envelope["v"] as? NSNumber,
            CFGetTypeID(number) != CFBooleanGetTypeID(),
            number.intValue == 2,
            let ref = envelope["ref"] as? String,
            let box = envelope["box"] as? String else { return nil }
      self.ref = ref
      self.box = box
    }
  }

  static func placeholder(_ original: UNNotificationContent) -> UNMutableNotificationContent {
    let content = UNMutableNotificationContent()
    content.title = placeholderTitle
    content.body = placeholderBody
    content.sound = original.sound
    return content
  }

  /// Used again by the app at presentation, action, clear and tap time, even if the NSE was skipped.
  static func verifiedMessage(
    in userInfo: [AnyHashable: Any],
    sharedKey: (String) throws -> SymmetricKey = { try NotificationKeyStore.live.sharedKey(ref: $0) }
  ) -> Verified? {
    Envelope(userInfo).flatMap { verify($0, sharedKey: sharedKey) }
  }

  static func verify(
    _ envelope: Envelope,
    sharedKey: (String) throws -> SymmetricKey = { try NotificationKeyStore.live.sharedKey(ref: $0) }
  ) -> Verified? {
    guard let text = try? NotificationCrypto.openText(box: envelope.box, ref: envelope.ref, key: sharedKey(envelope.ref)),
          let message = PushMessage.parse(text) else { return nil }
    return Verified(ref: envelope.ref, box: envelope.box, message: message)
  }

  /// The session `content(_:verified:)` wrote into the thread after verifying,
  /// read without the keychain. Only for clearing delivered notifications:
  /// presentation, actions and taps still authenticate the box.
  static func threadSessionID(of content: UNNotificationContent) -> String? {
    guard let envelope = Envelope(content.userInfo) else { return nil }
    let prefix = "\(envelope.ref):"
    guard content.threadIdentifier.hasPrefix(prefix) else { return nil }
    let sessionID = String(content.threadIdentifier.dropFirst(prefix.count))
    return NotificationCrypto.isValid(sessionID: sessionID) ? sessionID : nil
  }

  static func content(
    _ original: UNNotificationContent,
    verified: Verified?,
    shown: PushShown? = nil,
    quiet: Bool = false
  ) -> UNMutableNotificationContent {
    let content = placeholder(original)
    // Keep the encrypted envelope so the app authenticates independently on tap.
    // No clear siblings (including the separate local-share router) survive.
    if let envelope = original.userInfo["opencode"] as? [String: Any] {
      content.userInfo = ["opencode": envelope.filter { ["v", "ref", "box"].contains($0.key) }]
    }
    guard let verified else { return content }
    content.userInfo = ["opencode": ["v": 2, "ref": verified.ref, "box": verified.box]]
    if let sessionID = verified.message.sessionID {
      content.threadIdentifier = "\(verified.ref):\(sessionID)"
    }
    if let shown = shown ?? PushShown.from(verified.message) {
      content.title = shown.title
      content.subtitle = shown.notificationSubtitle
      content.body = shown.notificationBody
      content.categoryIdentifier = CategoryID.for(shown)
    }
    // Without Apple's filtering entitlement, the extension can't drop a stale
    // alert push; deliver it passively with no sound instead.
    if quiet {
      content.sound = nil
      content.interruptionLevel = .passive
      content.categoryIdentifier = ""
    }
    return content
  }

  /// The push with the badge the app left for its session, when it counts
  /// one (`AppBadgeLedger`). Returns `content` unchanged when unverified, when
  /// no ledger exists, or when the push is suppressed or carries another ref.
  static func badged(
    _ content: UNNotificationContent,
    verified: Verified?,
    defaults: UserDefaults? = AppBadgeLedger.groupDefaults
  ) -> UNNotificationContent {
    guard let verified,
          let sessionID = verified.message.sessionID,
          verified.message.type != "clear",
          var ledger = AppBadgeLedger.load(from: defaults),
          let badge = ledger.badge(afterPushFor: sessionID, ref: verified.ref),
          let mutable = content.mutableCopy() as? UNMutableNotificationContent else { return content }
    ledger.save(to: defaults)
    mutable.badge = NSNumber(value: badge)
    return mutable
  }

  /// Static notification categories registered by the app at launch.
  static func categories() -> Set<UNNotificationCategory> {
    let allow = UNNotificationAction(identifier: ActionID.allow, title: "Allow", options: [.authenticationRequired])
    let always = UNNotificationAction(identifier: ActionID.alwaysAllow, title: "Always Allow", options: [.authenticationRequired])
    let deny = UNNotificationAction(identifier: ActionID.deny, title: "Deny", options: [.destructive, .authenticationRequired])
    let answer = UNTextInputNotificationAction(
      identifier: ActionID.answer,
      title: "Reply",
      options: [.authenticationRequired],
      textInputButtonTitle: "Send",
      textInputPlaceholder: "Type your own answer"
    )
    let reply = UNTextInputNotificationAction(
      identifier: ActionID.reply,
      title: "Reply",
      options: [.authenticationRequired],
      textInputButtonTitle: "Send",
      textInputPlaceholder: "Reply to OpenCode"
    )
    let open = UNNotificationAction(identifier: ActionID.open, title: "Open", options: [.foreground])

    var result: Set<UNNotificationCategory> = [
      UNNotificationCategory(identifier: CategoryID.questionReply, actions: [answer], intentIdentifiers: []),
      UNNotificationCategory(identifier: CategoryID.turnReply, actions: [reply], intentIdentifiers: []),
      UNNotificationCategory(identifier: CategoryID.open, actions: [open], intentIdentifiers: []),
    ]
    for hasAllow in [false, true] {
      for hasAlways in [false, true] {
        for hasDeny in [false, true] {
          let id = CategoryID.permission(allow: hasAllow, always: hasAlways, deny: hasDeny)
          guard !id.isEmpty else { continue }
          var actions: [UNNotificationAction] = []
          if hasAllow { actions.append(allow) }
          if hasAlways { actions.append(always) }
          if hasDeny { actions.append(deny) }
          result.insert(UNNotificationCategory(identifier: id, actions: actions, intentIdentifiers: []))
        }
      }
    }
    return result
  }
}
