import Foundation
import UserNotifications

/// Decrypt locally before routing, replacing or counting a push. Failure stays generic.
final class NotificationService: UNNotificationServiceExtension {
  private let lock = NSLock()
  private var handler: ((UNNotificationContent) -> Void)?
  private var fallback: UNNotificationContent?

  override func didReceive(_ request: UNNotificationRequest, withContentHandler contentHandler: @escaping (UNNotificationContent) -> Void) {
    lock.lock()
    handler = contentHandler
    fallback = NotificationContent.content(request.content, verified: nil)
    lock.unlock()

    guard let verified = NotificationContent.verifiedMessage(in: request.content.userInfo) else {
      complete(NotificationContent.content(request.content, verified: nil), verified: nil, countsBadge: false)
      return
    }
    let shown = PushShown.from(verified.message)
    guard let shown else {
      complete(NotificationContent.content(request.content, verified: verified, quiet: true), verified: verified, countsBadge: false)
      return
    }
    let key = verified.message.ledgerKey(ref: verified.ref)
    let outcome = PushLedger.update { ledger in
      ledger.message(key: key, time: verified.message.time, requestID: request.identifier, now: PushLedger.nowMilliseconds())
    }
    if !outcome.replaced.isEmpty {
      UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: outcome.replaced)
    }
    let content = NotificationContent.content(request.content, verified: verified, shown: shown, quiet: !outcome.show)
    complete(content, verified: verified, countsBadge: outcome.show)
  }

  override func serviceExtensionTimeWillExpire() {
    complete(nil, verified: nil, countsBadge: false)
  }

  private func complete(_ decrypted: UNNotificationContent?, verified: NotificationContent.Verified?, countsBadge: Bool) {
    lock.lock()
    guard let handler, let fallback else {
      lock.unlock()
      return
    }
    self.handler = nil
    self.fallback = nil
    let content: UNNotificationContent
    if let decrypted {
      content = countsBadge ? NotificationContent.badged(decrypted, verified: verified) : decrypted
    } else {
      content = fallback
    }
    lock.unlock()
    handler(content)
  }
}
