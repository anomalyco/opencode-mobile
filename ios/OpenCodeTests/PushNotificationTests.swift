import ComposableArchitecture
import CryptoKit
import Foundation
import Testing
import UIKit
import UserNotifications
@testable import OpenCode

@MainActor
@Suite(.serialized)
struct PushNotificationTests {
  private let relay = URL(string: "https://relay.example")!
  private let server = OpenCodeServer(url: "https://saved.example", username: "kit", password: "pw")
  private let refA = "11111111-1111-1111-1111-111111111111"
  private let refB = "22222222-2222-2222-2222-222222222222"

  // MARK: - Parsing & rendering

  @Test func parsesPermissionAndRendersActionsAndTruncation() throws {
    let raw = """
    {
      "v": 1, "type": "permission", "id": "per_1", "time": 1000,
      "sessionID": "ses_parent", "directory": "/work/shop", "attention": true,
      "title": "Fix login", "body": "Needs permission: shell",
      "data": {
        "requestID": "per_1", "replySessionID": "ses_child", "action": "shell",
        "resources": ["git add .", "git push origin main"],
        "decisions": ["once", "always", "reject"],
        "extra": "ignored"
      }
    }
    """
    let message = try #require(PushMessage.parse(raw))
    #expect(message.version == 1)
    #expect(message.sessionID == "ses_parent")
    #expect(message.permission?.replySessionID == "ses_child")
    #expect(message.ledgerKey(ref: refA) == "\(refA):per_1")

    let shown = try #require(PushShown.from(message))
    #expect(shown.kind == .permission)
    #expect(shown.notificationSubtitle == "Wants to run 2 commands")
    #expect(shown.notificationBody == "$ git add .\n$ git push origin main")
    #expect(shown.actions == [.allow, .alwaysAllow, .deny])
    #expect(NotificationContent.CategoryID.for(shown) == "opencode.permission.allow.always.deny")
    #expect(NotificationContent.CategoryID.isNeedsInput(NotificationContent.CategoryID.for(shown)) == true)

    // Truncated or incomplete permissions only offer Open.
    var truncated = message
    truncated.permission?.truncated = true
    let truncatedShown = try #require(PushShown.from(truncated))
    #expect(truncatedShown.actions == [.open])
    #expect(NotificationContent.CategoryID.for(truncatedShown) == NotificationContent.CategoryID.open)

    var incomplete = message
    incomplete.permission?.resourceCount = 5
    let incompleteShown = try #require(PushShown.from(incomplete))
    #expect(incompleteShown.actions == [.open])
    #expect(incompleteShown.note == "3 more")

    // Wildcard resource shows only the summary without a subtitle.
    var wildcard = message
    wildcard.permission?.resources = ["*"]
    wildcard.permission?.decisions = ["once", "reject"]
    let wildcardShown = try #require(PushShown.from(wildcard))
    #expect(wildcardShown.notificationSubtitle.isEmpty)
    #expect(wildcardShown.notificationBody == "Wants to run a command")
    #expect(wildcardShown.actions == [.allow, .deny])
    #expect(NotificationContent.CategoryID.for(wildcardShown) == "opencode.permission.allow.deny")
  }

  @Test func parsesFormAndChoosesReplyOrOpen() throws {
    let raw = """
    {
      "v": 1, "type": "form", "id": "frm_1", "time": 2000,
      "sessionID": "ses_parent", "title": "Fix login", "body": "Which database?",
      "data": {
        "formID": "frm_1", "replySessionID": "ses_child", "kind": "question",
        "fieldCount": 1, "inlineReply": true,
        "fields": [{
          "key": "q0", "type": "string", "title": "Database",
          "description": "Which database?", "custom": true,
          "options": [
            {"label": "Postgres"},
            {"label": "SQLite", "value": "sqlite"},
            {"label": "MySQL"},
            {"label": "DuckDB"}
          ]
        }]
      }
    }
    """
    let message = try #require(PushMessage.parse(raw))
    let shown = try #require(PushShown.from(message))
    #expect(shown.kind == .question)
    #expect(shown.rows.map(\.label) == ["Postgres", "SQLite", "MySQL"])
    #expect(shown.rows[1].value == "sqlite")
    #expect(shown.more == 1)
    #expect(shown.actions == [.answerTyped])
    #expect(shown.notificationBody.contains("• Postgres"))
    #expect(shown.notificationBody.contains("1 more option"))
    #expect(NotificationContent.CategoryID.for(shown) == NotificationContent.CategoryID.questionReply)

    // Option-only (custom == false) offers Open on iOS since category titles are static.
    var noCustom = message
    noCustom.form?.fields[0].custom = false
    #expect(PushShown.from(noCustom)?.actions == [.open])

    // Multi-field and multiselect offer Open.
    var multiField = message
    multiField.form?.fieldCount = 2
    let multiShown = try #require(PushShown.from(multiField))
    #expect(multiShown.actions == [.open])
    #expect(multiShown.note == "Question 1 of 2")

    var multiselect = message
    multiselect.form?.fields[0].type = "multiselect"
    #expect(PushShown.from(multiselect)?.actions == [.open])
  }

  @Test func parsesTurnSucceededFailedPluginUnknownAndClear() throws {
    let ok = try #require(PushMessage.parse(##"{"v":1,"type":"turn","id":"ses_1","time":3000,"sessionID":"ses_1","title":"Ship","body":"Finished","data":{"outcome":"succeeded","text":"# Done\n- Fixed **bug** in [auth](https://example.com)\n```sh\ntest\n```\nAll `tests` pass.","background":{"shell":1,"image":1}}}"##))
    let okShown = try #require(PushShown.from(ok))
    #expect(okShown.kind == .finished)
    #expect(okShown.text == "All tests pass.")
    #expect(okShown.expandedText == "Done\n• Fixed bug in auth\ntest\nAll tests pass.")
    #expect(okShown.note == "2 background jobs still running")
    #expect(okShown.actions == [.replyToSession])
    #expect(NotificationContent.CategoryID.isNeedsInput(NotificationContent.CategoryID.for(okShown)) == false)

    let rate = try #require(PushMessage.parse(#"{"v":1,"type":"turn","id":"ses_1","time":3001,"sessionID":"ses_1","title":"Ship","body":"Failed","data":{"outcome":"failed","error":{"type":"provider.rate-limit","retryAfterMs":30000}}}"#))
    #expect(PushShown.from(rate)?.text == "Rate limited. Try again in 30 seconds.")

    let rateMin = try #require(PushMessage.parse(#"{"v":1,"type":"turn","id":"ses_1","time":3002,"sessionID":"ses_1","title":"Ship","body":"Failed","data":{"outcome":"failed","error":{"type":"provider.rate-limit","retryAfterMs":180000}}}"#))
    #expect(PushShown.from(rateMin)?.text == "Rate limited. Try again in 3 minutes.")

    let auth = try #require(PushMessage.parse(#"{"v":1,"type":"turn","id":"ses_1","time":3003,"sessionID":"ses_1","title":"Ship","body":"Failed","data":{"outcome":"failed","error":{"type":"provider.auth"}}}"#))
    #expect(PushShown.from(auth)?.text == "The provider didn’t accept the sign-in")

    let plugin = try #require(PushMessage.parse(#"{"v":1,"type":"plugin","id":"plg_1","time":3004,"sessionID":"ses_sub","title":"Deploy","body":"Preview is live","data":{}}"#))
    let pluginShown = try #require(PushShown.from(plugin))
    #expect(pluginShown.kind == .other)
    #expect(pluginShown.title == "Deploy")
    #expect(pluginShown.notificationBody == "Preview is live")
    #expect(NotificationContent.CategoryID.for(pluginShown).isEmpty)

    let future = try #require(PushMessage.parse(#"{"v":99,"type":"mystery","id":"m_1","time":3005,"body":"Fallback body","data":{}}"#))
    let futureShown = try #require(PushShown.from(future))
    #expect(futureShown.kind == .other)
    #expect(futureShown.title == "OpenCode")
    #expect(futureShown.notificationBody == "Fallback body")
    #expect(futureShown.actions.isEmpty)

    let noBody = try #require(PushMessage.parse(#"{"v":2,"type":"mystery","id":"m_2","time":3006}"#))
    #expect(PushShown.from(noBody) == nil)

    let clear = try #require(PushMessage.parse(#"{"v":1,"type":"clear","ids":["per_1","per_2"],"time":4000}"#))
    #expect(clear.ids == ["per_1", "per_2"])
    #expect(PushShown.from(clear) == nil)

    // Booleans and strings must not parse as integer version numbers.
    #expect(PushMessage.parse(#"{"v":true,"type":"turn"}"#) == nil)
    #expect(PushMessage.parse(#"{"v":"1","type":"turn"}"#) == nil)
    // Invalid session IDs are dropped rather than routed.
    let badSession = try #require(PushMessage.parse(#"{"v":1,"type":"plugin","sessionID":"../bad","body":"Hi"}"#))
    #expect(badSession.sessionID == nil)
  }

  @Test func categoriesCoverEveryPermissionSubsetAndReplies() {
    let ids = Set(NotificationContent.categories().map(\.identifier))
    #expect(ids.count == 10) // 7 non-empty permission subsets + questionReply + turnReply + open
    #expect(ids.contains("opencode.permission.allow.always.deny"))
    #expect(ids.contains("opencode.permission.allow.deny"))
    #expect(ids.contains(NotificationContent.CategoryID.questionReply))
    #expect(ids.contains(NotificationContent.CategoryID.turnReply))
    #expect(ids.contains(NotificationContent.CategoryID.open))
  }

  // MARK: - Ledger ordering, replacement, clears & server isolation

  @Test func ledgerOrdersReplacesClearsAndSeparatesServers() {
    var ledger = PushLedger()
    let keyA = "\(refA):per_1"
    let keyB = "\(refB):per_1"

    let first = ledger.message(key: keyA, time: 100, requestID: "req_1", now: 1000)
    #expect(first.show)
    #expect(first.replaced.isEmpty)

    // Newer message replaces the earlier request ID.
    let second = ledger.message(key: keyA, time: 200, requestID: "req_2", now: 1001)
    #expect(second.show)
    #expect(second.replaced == ["req_1"])

    // Older message is stale, doesn't replace req_2, and is still tracked for later removal.
    let late = ledger.message(key: keyA, time: 150, requestID: "req_late", now: 1002)
    #expect(!late.show)
    #expect(late.replaced.isEmpty)

    // Same notification id on another server stays separate.
    let other = ledger.message(key: keyB, time: 100, requestID: "req_b", now: 1003)
    #expect(other.show)
    #expect(other.replaced.isEmpty)

    // Older clear does not remove a newer shown notification.
    let oldClear = ledger.clear(key: keyA, time: 199, now: 1004)
    #expect(!oldClear.remove)
    #expect(oldClear.requestIDs.isEmpty)

    // Clear at or after shown time removes server A's request IDs only.
    let clearA = ledger.clear(key: keyA, time: 200, now: 1005)
    #expect(clearA.remove)
    #expect(Set(clearA.requestIDs) == ["req_2", "req_late"])
    #expect(ledger.shown[keyB] == 100)

    // A late message arriving after a clear with time <= clear is suppressed.
    let afterClear = ledger.message(key: keyA, time: 200, requestID: "req_3", now: 1006)
    #expect(!afterClear.show)

    // After 24 hours, old entries are pruned.
    let future = 1006 + PushLedger.keepMilliseconds + 1
    let pruned = ledger.message(key: keyA, time: 200, requestID: "req_4", now: future)
    #expect(pruned.show)
    #expect(ledger.shown[keyB] == nil)
  }

  @Test func staleContentIsDeliveredQuietlyWithoutActions() throws {
    let message = try #require(PushMessage.parse(#"{"v":1,"type":"permission","id":"per_1","time":1,"sessionID":"ses_1","title":"T","body":"B","data":{"requestID":"per_1","replySessionID":"ses_1","action":"shell","resources":["ls"],"decisions":["once","reject"]}}"#))
    let verified = NotificationContent.Verified(ref: refA, box: "box", message: message)
    let original = UNMutableNotificationContent()
    original.sound = .default
    let quiet = NotificationContent.content(original, verified: verified, quiet: true)
    #expect(quiet.sound == nil)
    #expect(quiet.interruptionLevel == .passive)
    #expect(quiet.categoryIdentifier.isEmpty)
  }

  // MARK: - Registration, settings, mute sync, clears, actions & upgrades

  @Test func savedDecodesLegacyKeychainRecordWithoutSettings() throws {
    let raw = #"{"refs":{"srv":"\#(refA)"},"callbacks":{}}"#
    let decoded = try JSONDecoder().decode(SessionNotifications.Saved.self, from: Data(raw.utf8))
    #expect(decoded.refs == ["srv": refA])
    #expect(decoded.callbacks.isEmpty)
    #expect(decoded.settings.isEmpty)
    #expect(decoded.retired.isEmpty)
  }

  @Test func registersReusesForADayAndReregistersOnExpiryKeyTokenOrSetting() async {
    @Shared(.keychain("session-notification-callbacks")) var saved = SessionNotifications.Saved()
    @Shared(.savedServers) var savedServers: [OpenCodeServer]
    let beforeSaved = saved
    let beforeServers = savedServers
    defer {
      $saved.withLock { $0 = beforeSaved }
      $savedServers.withLock { $0 = beforeServers }
    }
    $saved.withLock { $0 = .init() }
    $savedServers.withLock { $0 = [server] }

    let clock = LockIsolated(Date(timeIntervalSince1970: 1_800_000_000))
    let phoneKey = LockIsolated("phone-key-1")
    let mints = LockIsolated(0)
    let registrations = LockIsolated<[(url: String, key: String, level: String)]>([])
    let established = LockIsolated<[String]>([])
    let removed = LockIsolated<[String]>([])

    await withDependencies {
      $0.notificationKeys.prepare = { _ in phoneKey.value }
      $0.notificationKeys.establish = { _, serverKey in established.withValue { $0.append(serverKey) } }
      $0.notificationKeys.remove = { _ in }
      $0.openCodeClient.registerPushDevice = { _, _, url, _, key, _, level in
        registrations.withValue { $0.append((url.absoluteString, key, level)) }
        return "server-key-\(registrations.value.count)"
      }
      $0.openCodeClient.removePushDevice = { _, ref in removed.withValue { $0.append(ref) } }
      $0.openCodeClient.mutedPushSessions = { _, _ in [] }
    } operation: {
      let notifications = SessionNotifications(
        relayURL: relay,
        environment: "development",
        requestRemoteNotifications: {},
        mint: { _, _, _ in
          let n = mints.withValue { $0 += 1; return $0 }
          return .init(url: relay.appending(path: "v2/notify/cb_\(n)"), expiresAt: clock.value.addingTimeInterval(30 * 86_400))
        },
        readPermission: { .enabled },
        now: { clock.value },
        ledgerDefaults: { nil },
        removeDeliveredForServer: { _ in },
        removeDeliveredKeys: { _, _ in },
        postSendFailure: { _, _ in }
      )
      notifications.didRegister(deviceToken: Data([0xaa, 0xbb]))

      // Initial register mints once and registers once.
      await notifications.register(server: server)
      #expect(mints.value == 1)
      #expect(registrations.value.count == 1)
      #expect(registrations.value.last?.level == "all")
      #expect(established.value == ["server-key-1"])

      // Same day, unchanged: skipped.
      clock.withValue { $0 = $0.addingTimeInterval(3_600) }
      await notifications.register(server: server)
      #expect(registrations.value.count == 1)

      // After 24h: re-registers reusing the same callback.
      clock.withValue { $0 = $0.addingTimeInterval(86_400) }
      await notifications.register(server: server)
      #expect(mints.value == 1)
      #expect(registrations.value.count == 2)

      // Callback within 3 days of expiry: mints a fresh callback and re-registers.
      clock.withValue { $0 = $0.addingTimeInterval(27 * 86_400) }
      await notifications.register(server: server)
      #expect(mints.value == 2)
      #expect(registrations.value.count == 3)
      #expect(registrations.value.last?.url.hasSuffix("/cb_2") == true)

      // Changed device public key: mints a fresh callback and re-registers.
      phoneKey.setValue("phone-key-2")
      await notifications.register(server: server)
      #expect(mints.value == 3)
      #expect(registrations.value.count == 4)
      #expect(registrations.value.last?.key == "phone-key-2")

      // Changed level via setSetting: forces re-registration with same callback.
      let changed = await notifications.setSetting(server: server, PushSetting(isOn: true, level: .attention))
      #expect(changed)
      #expect(mints.value == 3)
      #expect(registrations.value.count == 5)
      #expect(registrations.value.last?.level == "attention")
      #expect(notifications.setting(forServerKey: server.persistenceID).level == .attention)

      // New APNs token: mints and re-registers.
      notifications.didRegister(deviceToken: Data([0xcc, 0xdd]))
      await notifications.register(server: server)
      #expect(mints.value == 4)
      #expect(registrations.value.last?.url.hasSuffix("/cb_4") == true)

      // Turning off deletes the device and skips subsequent register calls.
      let off = await notifications.setSetting(server: server, PushSetting(isOn: false, level: .attention))
      #expect(off)
      #expect(removed.value.count == 1)
      let countAfterOff = registrations.value.count
      await notifications.register(server: server)
      #expect(registrations.value.count == countAfterOff)
    }
  }

  @Test func turningOffUnregisteredServerSendsNothingAndFailedChoiceIsNotSaved() async {
    @Shared(.keychain("session-notification-callbacks")) var saved = SessionNotifications.Saved()
    let before = saved
    defer { $saved.withLock { $0 = before } }
    $saved.withLock { $0 = .init() }

    let deleteCalls = LockIsolated(0)
    let shouldFail = LockIsolated(false)
    let removedKeys = LockIsolated<[String]>([])
    let removedServers = LockIsolated<[String]>([])

    await withDependencies {
      $0.notificationKeys.remove = { ref in removedKeys.withValue { $0.append(ref) } }
      $0.openCodeClient.removePushDevice = { _, _ throws(OpenCodeClientError) in
        deleteCalls.withValue { $0 += 1 }
        if shouldFail.value { throw OpenCodeClientError(message: "Offline") }
      }
    } operation: {
      let notifications = SessionNotifications(
        relayURL: relay,
        environment: "development",
        requestRemoteNotifications: {},
        mint: { _, _, _ in nil },
        readPermission: { .enabled },
        ledgerDefaults: { nil },
        removeDeliveredForServer: { ref in removedServers.withValue { $0.append(ref) } },
        removeDeliveredKeys: { _, _ in },
        postSendFailure: { _, _ in }
      )
      // Never registered (no ref): turning off sends no DELETE.
      #expect(await notifications.setSetting(server: server, PushSetting(isOn: false)))
      #expect(deleteCalls.value == 0)
      #expect(notifications.setting(forServerKey: server.persistenceID).isOn == false)

      // With a ref and a failing server, turning off does not overwrite the saved choice.
      $saved.withLock {
        $0.refs[server.persistenceID] = refA
        $0.settings[server.persistenceID] = PushSetting(isOn: true, level: .all)
      }
      shouldFail.setValue(true)
      #expect(await notifications.setSetting(server: server, PushSetting(isOn: false)) == false)
      #expect(notifications.setting(forServerKey: server.persistenceID).isOn == true)

      // Forgetting drops ref, setting, key and delivered notifications.
      await notifications.forget(serverKey: server.persistenceID)
      #expect(notifications.savedRef(forServerKey: server.persistenceID) == nil)
      #expect(removedKeys.value == [refA])
      #expect(removedServers.value == [refA])
    }
  }

  @Test func syncMutedDiffsAgainstServerBells() async {
    @Shared(.keychain("session-notification-callbacks")) var saved = SessionNotifications.Saved()
    @Shared(.mutedSessionKeys) var muted: Set<String>
    let beforeSaved = saved
    let beforeMuted = muted
    defer {
      $saved.withLock { $0 = beforeSaved }
      $muted.withLock { $0 = beforeMuted }
    }
    $saved.withLock { $0 = .init(refs: [server.persistenceID: refA]) }
    $muted.withLock { $0 = ["\(server.persistenceID)|ses_keep", "\(server.persistenceID)|ses_add", "other|ses_ignore"] }

    let calls = LockIsolated<[(String, Bool)]>([])
    await withDependencies {
      $0.openCodeClient.mutedPushSessions = { _, _ in ["ses_keep", "ses_drop"] }
      $0.openCodeClient.setPushSessionMuted = { _, _, sessionID, isMuted in
        calls.withValue { $0.append((sessionID, isMuted)) }
      }
    } operation: {
      let notifications = SessionNotifications(relayURL: relay, environment: "development", requestRemoteNotifications: {}, mint: { _, _, _ in nil }, readPermission: { .enabled }, ledgerDefaults: { nil }, removeDeliveredForServer: { _ in }, removeDeliveredKeys: { _, _ in }, postSendFailure: { _, _ in })
      await notifications.syncMuted(server: server)
    }
    #expect(calls.value.count == 2)
    #expect(calls.value[0].0 == "ses_add" && calls.value[0].1 == true)
    #expect(calls.value[1].0 == "ses_drop" && calls.value[1].1 == false)
  }

  @Test func upgradeClearsLegacyAlwaysNotifyOnlyAfterNativeRegistrationSucceeds() async {
    @Shared(.keychain("session-notification-callbacks")) var saved = SessionNotifications.Saved()
    let before = saved
    defer { $saved.withLock { $0 = before } }
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let oldURL = relay.appending(path: "v2/notify/old_cb")
    let newURL = relay.appending(path: "v2/notify/new_cb")
    $saved.withLock {
      $0 = .init(
        refs: [server.persistenceID: refA],
        callbacks: [server.persistenceID: .init(url: oldURL, expiresAt: now.addingTimeInterval(3_600), token: "aabb", environment: "development", phonePublicKey: "pk")]
      )
    }

    let unsupported = LockIsolated(true)
    let established = LockIsolated(0)
    let cleared = LockIsolated<[(String, Set<String>)]>([])

    await withDependencies {
      $0.notificationKeys.prepare = { _ in "pk" }
      $0.notificationKeys.establish = { _, _ in established.withValue { $0 += 1 } }
      $0.openCodeClient.registerPushDevice = { _, _, _, _, _, _, _ throws(OpenCodeClientError) in
        if unsupported.value { throw OpenCodeClientError(message: "Not found", statusCode: 404) }
        return "server-pk"
      }
      $0.openCodeClient.mutedPushSessions = { _, _ in [] }
      $0.openCodeClient.clearLegacyAlwaysNotify = { _, sessionID, urls in
        cleared.withValue { $0.append((sessionID, urls)) }
      }
    } operation: {
      let notifications = SessionNotifications(
        relayURL: relay,
        environment: "development",
        requestRemoteNotifications: {},
        mint: { _, _, _ in .init(url: newURL, expiresAt: now.addingTimeInterval(30 * 86_400)) },
        readPermission: { .enabled },
        now: { now },
        ledgerDefaults: { nil },
        removeDeliveredForServer: { _ in },
        removeDeliveredKeys: { _, _ in },
        postSendFailure: { _, _ in }
      )
      notifications.didRegister(deviceToken: Data([0xaa, 0xbb]))

      // Queued before registration; unsupported server (404) neither overwrites the key nor clears metadata.
      await notifications.clearLegacyAlwaysNotify(server: server, sessionIDs: ["ses_always"])
      await notifications.register(server: server)
      #expect(established.value == 0)
      #expect(cleared.value.isEmpty)

      // Once the server supports native push, registration clears matching old or current callback.
      unsupported.setValue(false)
      await notifications.register(server: server)
      #expect(established.value == 1)
      #expect(cleared.value.count == 1)
      #expect(cleared.value[0].0 == "ses_always")
      #expect(cleared.value[0].1 == [oldURL.absoluteString, newURL.absoluteString])
    }
  }

  @Test func silentClearAndForegroundPresentationFollowLedgerAndVisibleSession() async throws {
    let suite = "ai.opencode.test.push.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }

    _ = PushLedger.update(in: defaults) { ledger in
      _ = ledger.message(key: "\(refA):per_1", time: 100, requestID: "req_1", now: 1000)
      _ = ledger.message(key: "\(refB):per_1", time: 100, requestID: "req_b", now: 1000)
    }

    let clearMsg = try #require(PushMessage.parse(#"{"v":1,"type":"clear","ids":["per_1"],"time":150}"#))
    let lateMsg = try #require(PushMessage.parse(#"{"v":1,"type":"turn","id":"per_1","time":120,"sessionID":"ses_other","title":"T","body":"B","data":{"outcome":"succeeded"}}"#))
    let visibleMsg = try #require(PushMessage.parse(#"{"v":1,"type":"turn","id":"ses_vis","time":200,"sessionID":"ses_vis","title":"T","body":"B","data":{"outcome":"succeeded"}}"#))
    let removed = LockIsolated<(Set<String>, [String])>(([], []))

    await withDependencies {
      $0.notificationKeys.verify = { envelope in
        switch envelope.box {
        case "clear": .init(ref: envelope.ref, box: envelope.box, message: clearMsg)
        case "late": .init(ref: envelope.ref, box: envelope.box, message: lateMsg)
        case "visible": .init(ref: envelope.ref, box: envelope.box, message: visibleMsg)
        default: nil
        }
      }
    } operation: {
      let notifications = SessionNotifications(
        relayURL: relay,
        environment: "development",
        requestRemoteNotifications: {},
        mint: { _, _, _ in nil },
        readPermission: { .enabled },
        now: { Date(timeIntervalSince1970: 2) },
        ledgerDefaults: { defaults },
        removeDeliveredForServer: { _ in },
        removeDeliveredKeys: { keys, ids in removed.setValue((keys, ids)) },
        postSendFailure: { _, _ in }
      )
      notifications.visibleSessionID = "ses_vis"

      let result = await notifications.handleSilentPush(.init(ref: refA, box: "clear"))
      #expect(result == .newData)
      #expect(removed.value.0 == ["\(refA):per_1"])
      #expect(removed.value.1 == ["req_1"])
      #expect(PushLedger.load(from: defaults).shown["\(refB):per_1"] == 100)

      // Foreground suppresses cleared/stale, visible session, and unverified boxes, but shows local notices.
      #expect(await notifications.presentation(for: .init(ref: refA, box: "late")) == [])
      #expect(await notifications.presentation(for: .init(ref: refA, box: "visible")) == [])
      #expect(await notifications.presentation(for: .init(ref: refA, box: "bad")) == [])
      #expect(await notifications.presentation(for: .init(ref: refA, box: "visible"), isRemote: false) == [.banner, .sound, .list])
    }
  }

  @Test func notificationActionsSendRepliesTreat404AsGoneAndReportFailures() async throws {
    @Shared(.keychain("session-notification-callbacks")) var saved = SessionNotifications.Saved()
    @Shared(.savedServers) var savedServers: [OpenCodeServer]
    let beforeSaved = saved
    let beforeServers = savedServers
    defer {
      $saved.withLock { $0 = beforeSaved }
      $savedServers.withLock { $0 = beforeServers }
    }
    $saved.withLock { $0 = .init(refs: [server.persistenceID: refA]) }
    $savedServers.withLock { $0 = [server] }

    let permReplies = LockIsolated<[(String, String, OpenCodePermissionReply)]>([])
    let formReplies = LockIsolated<[(String, String, [String: OpenCodeFormValue])]>([])
    let prompts = LockIsolated<[(String, String)]>([])
    let failures = LockIsolated<[String]>([])
    let permError = LockIsolated<OpenCodeClientError?>(nil)

    try await withDependencies {
      $0.openCodeClient.replyPermission = { _, sessionID, requestID, reply, _ throws(OpenCodeClientError) in
        if let error = permError.value { throw error }
        permReplies.withValue { $0.append((sessionID, requestID, reply)) }
      }
      $0.openCodeClient.replyForm = { _, sessionID, formID, answer in
        formReplies.withValue { $0.append((sessionID, formID, answer)) }
      }
      $0.openCodeClient.sendDeliveredPrompt = { _, sessionID, text, _ in
        prompts.withValue { $0.append((sessionID, text)) }
        return "msg_1"
      }
    } operation: {
      let notifications = SessionNotifications(
        relayURL: relay,
        environment: "development",
        requestRemoteNotifications: {},
        mint: { _, _, _ in nil },
        readPermission: { .enabled },
        ledgerDefaults: { nil },
        removeDeliveredForServer: { _ in },
        removeDeliveredKeys: { _, _ in },
        postSendFailure: { title, _ in failures.withValue { $0.append(title) } }
      )

      let perm = try #require(PushMessage.parse(#"{"v":1,"type":"permission","id":"per_1","sessionID":"ses_p","title":"Fix","body":"B","data":{"requestID":"per_1","replySessionID":"ses_c","action":"shell","resources":["ls"],"decisions":["once","reject"]}}"#))
      #expect(await notifications.handleAction(identifier: NotificationContent.ActionID.allow, userText: nil, verified: .init(ref: refA, box: "b", message: perm)) == .sent)
      #expect(permReplies.value.count == 1)
      #expect(permReplies.value[0].0 == "ses_c" && permReplies.value[0].2 == .once)

      // Decision not offered in the message is refused.
      #expect(await notifications.handleAction(identifier: NotificationContent.ActionID.alwaysAllow, userText: nil, verified: .init(ref: refA, box: "b", message: perm)) == .failed)
      #expect(failures.value == ["Fix"])

      // Already settled (409) is .gone with no failure notification.
      permError.setValue(OpenCodeClientError(message: "Settled", statusCode: 409))
      #expect(await notifications.handleAction(identifier: NotificationContent.ActionID.deny, userText: nil, verified: .init(ref: refA, box: "b", message: perm)) == .gone)
      #expect(failures.value.count == 1)

      // Typed question answer uses replySessionID and trims whitespace.
      let form = try #require(PushMessage.parse(#"{"v":1,"type":"form","id":"frm_1","sessionID":"ses_p","title":"Fix","body":"Q","data":{"formID":"frm_1","replySessionID":"ses_c","fieldCount":1,"inlineReply":true,"fields":[{"key":"q0","type":"string","custom":true}]}}"#))
      #expect(await notifications.handleAction(identifier: NotificationContent.ActionID.answer, userText: "  SQLite  ", verified: .init(ref: refA, box: "b", message: form)) == .sent)
      #expect(formReplies.value.first?.0 == "ses_c")
      #expect(formReplies.value.first?.2 == ["q0": .string("SQLite")])

      // Turn reply sends to the session.
      let turn = try #require(PushMessage.parse(#"{"v":1,"type":"turn","id":"ses_p","sessionID":"ses_p","title":"Fix","body":"Finished","data":{"outcome":"succeeded"}}"#))
      #expect(await notifications.handleAction(identifier: NotificationContent.ActionID.reply, userText: "Thanks!", verified: .init(ref: refA, box: "b", message: turn)) == .sent)
      #expect(prompts.value.first?.0 == "ses_p" && prompts.value.first?.1 == "Thanks!")
    }
  }
  @Test func moveKeepsRefCallbackSettingAndKeyAndReregistersUnderSameDeviceID() async {
    @Shared(.keychain("session-notification-callbacks")) var saved = SessionNotifications.Saved()
    let before = saved
    defer { $saved.withLock { $0 = before } }
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let cbURL = relay.appending(path: "v2/notify/cb_keep")
    let repaired = OpenCodeServer(url: server.url, username: "new-user", password: "new")
    $saved.withLock {
      $0 = .init(
        refs: [server.persistenceID: refA],
        callbacks: [server.persistenceID: .init(url: cbURL, expiresAt: now.addingTimeInterval(20 * 86_400), token: "aabb", environment: "development", phonePublicKey: "pk")],
        settings: [server.persistenceID: PushSetting(isOn: true, level: .attention)]
      )
    }

    let registeredRefs = LockIsolated<[(String, String)]>([])
    let removedKeys = LockIsolated<[String]>([])
    let deletedRefs = LockIsolated<[String]>([])

    await withDependencies {
      $0.notificationKeys.prepare = { _ in "pk" }
      $0.notificationKeys.establish = { _, _ in }
      $0.notificationKeys.remove = { ref in removedKeys.withValue { $0.append(ref) } }
      $0.openCodeClient.registerPushDevice = { _, ref, _, _, _, _, level in
        registeredRefs.withValue { $0.append((ref, level)) }
        return "server-pk"
      }
      $0.openCodeClient.removePushDevice = { _, ref in deletedRefs.withValue { $0.append(ref) } }
      $0.openCodeClient.mutedPushSessions = { _, _ in [] }
    } operation: {
      let notifications = SessionNotifications(
        relayURL: relay, environment: "development", requestRemoteNotifications: {},
        mint: { _, _, _ in Issue.record("Should reuse moved callback"); return nil },
        readPermission: { .enabled }, now: { now }, ledgerDefaults: { nil },
        removeDeliveredForServer: { _ in }, removeDeliveredKeys: { _, _ in }, postSendFailure: { _, _ in }
      )
      notifications.didRegister(deviceToken: Data([0xaa, 0xbb]))

      await notifications.register(server: server)
      #expect(registeredRefs.value.count == 1)

      await notifications.move(from: server, to: repaired.persistenceID)
      #expect(notifications.savedRef(forServerKey: server.persistenceID) == nil)
      #expect(notifications.savedRef(forServerKey: repaired.persistenceID) == refA)
      #expect(notifications.setting(forServerKey: repaired.persistenceID) == PushSetting(isOn: true, level: .attention))
      #expect(removedKeys.value.isEmpty)
      #expect(deletedRefs.value.isEmpty)

      // Next register re-registers under the same ref and level, reusing the callback.
      await notifications.register(server: repaired)
      #expect(registeredRefs.value.count == 2)
      #expect(registeredRefs.value[1].0 == refA && registeredRefs.value[1].1 == "attention")

      // If the destination already has its own ref, move unregisters and forgets the old one.
      let extra = OpenCodeServer(url: server.url, username: "extra", password: "pw")
      $saved.withLock {
        $0.refs[extra.persistenceID] = refB
        $0.callbacks[extra.persistenceID] = .init(url: relay.appending(path: "v2/notify/cb_b"), expiresAt: now.addingTimeInterval(10 * 86_400), token: "aabb", environment: "development", phonePublicKey: "pk")
      }
      await notifications.move(from: extra, to: repaired.persistenceID)
      #expect(notifications.savedRef(forServerKey: repaired.persistenceID) == refA)
      #expect(notifications.savedRef(forServerKey: extra.persistenceID) == nil)
      #expect(deletedRefs.value == [refB])
      #expect(removedKeys.value == [refB])
    }
  }

  @Test func offlineRemovalRetiresRefWithoutCredentialsAndReusesItUntilExpiry() async {
    @Shared(.keychain("session-notification-callbacks")) var saved = SessionNotifications.Saved()
    let before = saved
    defer { $saved.withLock { $0 = before } }
    let clock = LockIsolated(Date(timeIntervalSince1970: 1_800_000_000))
    let expiry = clock.value.addingTimeInterval(10 * 86_400)
    $saved.withLock {
      $0 = .init(
        refs: [server.persistenceID: refA],
        callbacks: [server.persistenceID: .init(url: relay.appending(path: "v2/notify/cb_1"), expiresAt: expiry, token: "aabb", environment: "development", phonePublicKey: "pk-1")]
      )
    }

    let deleteError = LockIsolated<OpenCodeClientError?>(OpenCodeClientError(message: "Offline"))
    let deletedRefs = LockIsolated<[String]>([])
    let registeredRefs = LockIsolated<[String]>([])
    let removedKeys = LockIsolated<[String]>([])

    await withDependencies {
      $0.notificationKeys.prepare = { _ in "pk-2" }
      $0.notificationKeys.establish = { _, _ in }
      $0.notificationKeys.remove = { ref in removedKeys.withValue { $0.append(ref) } }
      $0.openCodeClient.removePushDevice = { _, ref throws(OpenCodeClientError) in
        if let error = deleteError.value { throw error }
        deletedRefs.withValue { $0.append(ref) }
      }
      $0.openCodeClient.registerPushDevice = { _, ref, _, _, _, _, _ in
        registeredRefs.withValue { $0.append(ref) }
        return "server-pk-2"
      }
      $0.openCodeClient.mutedPushSessions = { _, _ in [] }
    } operation: {
      let notifications = SessionNotifications(
        relayURL: relay, environment: "development", requestRemoteNotifications: {},
        mint: { _, _, _ in .init(url: relay.appending(path: "v2/notify/cb_2"), expiresAt: clock.value.addingTimeInterval(30 * 86_400)) },
        readPermission: { .enabled }, now: { clock.value }, ledgerDefaults: { nil },
        removeDeliveredForServer: { _ in }, removeDeliveredKeys: { _, _ in }, postSendFailure: { _, _ in }
      )
      notifications.didRegister(deviceToken: Data([0xaa, 0xbb]))

      // Offline removal keeps only the retired ref, expiry and origin; forget drops key & callback.
      await notifications.unregister(server: server)
      await notifications.forget(serverKey: server.persistenceID)
      #expect(notifications.savedRef(forServerKey: server.persistenceID) == nil)
      #expect(removedKeys.value == [refA])
      #expect(saved.retired == [.init(ref: refA, expiresAt: expiry, origins: ["https://saved.example:443"])])

      // Re-adding (even under a new username, and with badge reading ref before register) reuses refA.
      let readded = OpenCodeServer(url: "https://saved.example", username: "other", password: "new")
      #expect(notifications.ref(forServerKey: readded.persistenceID) == refA)
      await notifications.register(server: readded)
      #expect(registeredRefs.value == [refA])
      #expect(saved.retired.isEmpty)

      // Online removal deletes on the server and does not retire the ref.
      deleteError.setValue(nil)
      await notifications.unregister(server: readded)
      await notifications.forget(serverKey: readded.persistenceID)
      #expect(deletedRefs.value == [refA])
      #expect(saved.retired.isEmpty)

      // Turning off notifications after re-adding deletes a waiting retired ref without registering.
      $saved.withLock {
        $0.retired = [.init(ref: refB, expiresAt: expiry, origins: ["https://saved.example:443"])]
      }
      #expect(await notifications.setSetting(server: server, PushSetting(isOn: false)))
      #expect(deletedRefs.value == [refA, refB])
      #expect(saved.retired.isEmpty)

      // A 404 (unsupported server) does not retire the ref.
      $saved.withLock {
        $0.refs[server.persistenceID] = refA
        $0.callbacks[server.persistenceID] = .init(url: relay.appending(path: "v2/notify/cb_3"), expiresAt: expiry, token: "aabb", environment: "development", phonePublicKey: "pk-2")
      }
      deleteError.setValue(OpenCodeClientError(message: "Not found", statusCode: 404))
      await notifications.unregister(server: server)
      await notifications.forget(serverKey: server.persistenceID)
      #expect(saved.retired.isEmpty)

      // An expired retired ref is pruned and not reused.
      $saved.withLock {
        $0.retired = [.init(ref: refA, expiresAt: expiry, origins: ["https://saved.example:443"])]
      }
      clock.setValue(expiry.addingTimeInterval(1))
      let fresh = notifications.ref(forServerKey: server.persistenceID)
      #expect(fresh != refA)
      #expect(saved.retired.isEmpty)
    }
  }
}
