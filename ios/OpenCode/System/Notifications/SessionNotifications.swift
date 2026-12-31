import Dependencies
import Foundation
import Sharing
import UIKit
import UserNotifications

/// Where a tapped notification leads: a saved server and one of its sessions.
nonisolated struct NotificationDestination: Equatable, Sendable {
  var serverKey: String
  var sessionID: String

  var isValid: Bool {
    !serverKey.isEmpty && serverKey.utf8.count <= 512 && NotificationCrypto.isValid(sessionID: sessionID)
  }
}

nonisolated enum NotificationPermission: Equatable, Sendable {
  case notDetermined, disabled, enabled
}

/// What a server notifies this device about; `rawValue` is the server's push level.
nonisolated enum PushLevel: String, Codable, Equatable, CaseIterable, Identifiable, Sendable {
  case all
  case attention

  var id: Self { self }

  var title: String {
    switch self {
    case .all: "Everything"
    case .attention: "Only When It Needs Me"
    }
  }
}

/// This device's notification choice for one server.
nonisolated struct PushSetting: Codable, Equatable, Sendable {
  var isOn = true
  var level: PushLevel = .all
}

nonisolated struct NotificationPermissionClient: Sendable {
  var status: @Sendable () async -> NotificationPermission
  var request: @Sendable () async -> NotificationPermission
  var openSettings: @Sendable () async -> Bool
}

nonisolated extension NotificationPermissionClient: DependencyKey {
  static let liveValue = Self(
    status: { await SessionNotifications.shared.permissionStatus() },
    request: { await SessionNotifications.shared.requestPermission() },
    openSettings: {
      await Task { @MainActor in
        // The page it opens is where the badge can be turned on: look again
        // when the person is back.
        SessionNotifications.shared.refreshBadgeAuthorization()
        guard let url = URL(string: UIApplication.openNotificationSettingsURLString) else { return false }
        return await ActiveScene.open(url)
      }.value
    }
  )
  static let testValue = Self(status: { .enabled }, request: { .enabled }, openSettings: { true })
}

/// This device's notifications from a server: its choice, and its registration
/// for OpenCode's built-in push API.
nonisolated struct SessionNotificationsClient: Sendable {
  /// Whether this build has a relay and an APNs environment to offer at all.
  var isAvailable: Bool
  /// This device's choice for a server (by persistence ID).
  var setting: @MainActor @Sendable (String) -> PushSetting = { _ in PushSetting() }
  /// Tells the server and saves the choice. False when the server couldn't be told; the choice stays unchanged.
  var setSetting: @Sendable (OpenCodeServer, PushSetting) async -> Bool = { _, _ in true }
  /// Registers this device with a connected server when notifications are on and allowed.
  var register: @Sendable (OpenCodeServer) async -> Void = { _ in }
  /// Whether the server supports built-in push; nil when it couldn't be asked.
  var isOffered: @Sendable (OpenCodeServer) async -> Bool? = { _ in true }
  /// Tells a server which sessions are muted on this device, so it sends no pushes for them.
  var syncMuted: @Sendable (OpenCodeServer) async -> Void = { _ in }
  /// Clears leftover `Always Notify` metadata pointing at this device's callback after upgrading.
  var clearLegacyAlwaysNotify: @Sendable (OpenCodeServer, [String]) async -> Void = { _, _ in }
  /// Moves a server's ref, callback and choice to a new persistence ID, keeping its key.
  var move: @Sendable (_ from: OpenCodeServer, _ to: String) async -> Void = { _, _ in }
  /// Removes this device from a server before forgetting it, keeping only the ref until expiry if offline.
  var unregister: @Sendable (OpenCodeServer) async -> Void = { _ in }
  /// Drops a removed server's ref, callback, choice, key and delivered notifications (by persistence ID).
  var forget: @Sendable (String) async -> Void = { _ in }
  /// The random `ref` a server's pushes carry, made and saved the first time it's asked for.
  var ref: @MainActor @Sendable (String) -> String = { _ in "" }
  /// Adds the badge to a permission granted before the app asked for it.
  var includeBadges: @Sendable () async -> Void = {}
  /// Tells notifications which session is on screen so its own don't show.
  var setVisibleSession: @MainActor @Sendable (_ shown: Bool, _ sessionID: String?) -> Void = { _, _ in }
  /// Whether the drawer button can show In-App Notices' label.
  var setShowsDrawerLabel: @MainActor @Sendable (Bool) -> Void = { _ in }
}

nonisolated extension SessionNotificationsClient: DependencyKey {
  static let liveValue = Self(
    isAvailable: SessionNotifications.isAvailable,
    setting: { SessionNotifications.shared.setting(forServerKey: $0) },
    setSetting: { await SessionNotifications.shared.setSetting(server: $0, $1) },
    register: { await SessionNotifications.shared.register(server: $0) },
    isOffered: { await SessionNotifications.shared.isOffered(server: $0) },
    syncMuted: { await SessionNotifications.shared.syncMuted(server: $0) },
    clearLegacyAlwaysNotify: { await SessionNotifications.shared.clearLegacyAlwaysNotify(server: $0, sessionIDs: $1) },
    move: { await SessionNotifications.shared.move(from: $0, to: $1) },
    unregister: { await SessionNotifications.shared.unregister(server: $0) },
    forget: { await SessionNotifications.shared.forget(serverKey: $0) },
    ref: { SessionNotifications.shared.ref(forServerKey: $0) },
    includeBadges: { await SessionNotifications.shared.includeBadges() },
    setVisibleSession: { shown, sessionID in
      let id = shown ? sessionID : nil
      if shown || SessionNotifications.shared.visibleSessionID == sessionID {
        SessionNotifications.shared.visibleSessionID = id
      }
    },
    setShowsDrawerLabel: { SessionNotifications.shared.showsDrawerLabel = $0 }
  )
  static let testValue = Self(isAvailable: true)
}

/// The device's notification keys (`NotificationKeyStore`). Keychain reads
/// cross to securityd, so every call runs off the main actor.
nonisolated struct NotificationKeysClient: Sendable {
  /// This phone's public key for `ref`, made the first time.
  var prepare: @Sendable (_ ref: String) async throws -> String
  var establish: @Sendable (_ ref: String, _ serverPublicKey: String) async throws -> Void
  var remove: @Sendable (_ ref: String) async throws -> Void
  /// The authenticated message, or nil when the box or key doesn't hold.
  var verify: @Sendable (NotificationContent.Envelope) async -> NotificationContent.Verified?
}

nonisolated extension NotificationKeysClient: DependencyKey {
  static let liveValue = Self(
    prepare: { ref in try await offMain { try NotificationKeyStore.live.prepare(ref: ref) } },
    establish: { ref, serverKey in try await offMain { try NotificationKeyStore.live.establish(ref: ref, serverPublicKey: serverKey) } },
    remove: { ref in try await offMain { try NotificationKeyStore.live.remove(ref: ref) } },
    verify: { envelope in await offMain { NotificationContent.verify(envelope) } }
  )

  @concurrent
  private static func offMain<T: Sendable>(_ work: @Sendable () throws -> T) async rethrows -> T {
    try work()
  }

  static let testValue = Self(
    prepare: { _ in throw NotificationKeyStore.Failure.missingKey },
    establish: { _, _ in throw NotificationKeyStore.Failure.missingKey },
    remove: { _ in },
    verify: { _ in nil }
  )
}

nonisolated extension DependencyValues {
  var notificationKeys: NotificationKeysClient {
    get { self[NotificationKeysClient.self] }
    set { self[NotificationKeysClient.self] = newValue }
  }

  var notificationPermission: NotificationPermissionClient {
    get { self[NotificationPermissionClient.self] }
    set { self[NotificationPermissionClient.self] = newValue }
  }

  var sessionNotifications: SessionNotificationsClient {
    get { self[SessionNotificationsClient.self] }
    set { self[SessionNotificationsClient.self] = newValue }
  }
}

/// This device's registration for OpenCode's built-in push notifications.
///
/// The relay is stateless. It seals the APNs token, the build's APNs
/// environment, and a random per-server `ref` into a callback URL, so the
/// OpenCode server never sees the token and the relay keeps nothing. The `ref`
/// is this device's ID on that server and how a push finds its saved server;
/// it is random, never derived from the server's address or credentials.
@MainActor
final class SessionNotifications {
  static let shared = SessionNotifications()

  /// The session on screen while the app is in the foreground. Its own
  /// notifications aren't shown: you're already looking at it.
  var visibleSessionID: String?
  /// Whether the drawer button can show In-App Notices' label; beside an
  /// iPad's sidebar it can't, and banners show as with it Off.
  var showsDrawerLabel = true

  @Dependency(\.notificationKeys) private var keys
  @Dependency(\.openCodeClient) private var openCodeClient

  /// The relay's origin from the build, or nil when this build has none.
  nonisolated static let relayURL: URL? = {
    guard let value = Bundle.main.object(forInfoDictionaryKey: "NotifyRelayURL") as? String,
          let url = URL(string: value.trimmingCharacters(in: .whitespaces)),
          url.scheme == "https", url.host() != nil else { return nil }
    return url
  }()

  // This value and aps-environment expand the same APNS_ENVIRONMENT build setting.
  nonisolated static let environment: String? = {
    let value = Bundle.main.object(forInfoDictionaryKey: "APNSEnvironment") as? String
    return value.flatMap { ["development", "production"].contains($0) ? $0 : nil }
  }()

  /// Whether this build can offer notifications at all.
  nonisolated static var isAvailable: Bool { relayURL != nil && environment != nil }

  nonisolated struct Minted: Equatable, Sendable {
    var url: URL
    var expiresAt: Date
  }

  enum ActionOutcome: Equatable, Sendable {
    case sent, gone, failed
  }

  private struct Registered: Equatable {
    var callbackURL: URL
    var level: PushLevel
    var checkAt: Date
  }

  private let relay: URL?
  private let apnsEnvironment: String?
  private let requestRemoteNotifications: @MainActor () -> Void
  private let mintCallback: @Sendable (_ token: String, _ environment: String, _ ref: String) async -> Minted?
  private let readPermission: (@Sendable () async -> NotificationPermission)?
  private let now: @Sendable () -> Date
  private let ledgerDefaults: () -> UserDefaults?
  private let removeDeliveredForServer: @Sendable (String) async -> Void
  private let removeDeliveredKeys: @Sendable (Set<String>, [String]) async -> Void
  private let postSendFailure: @Sendable (_ title: String, _ verified: NotificationContent.Verified) async -> Void

  var onOpen: (@MainActor (NotificationDestination) -> Void)? {
    didSet {
      if let onOpen, let pendingDestination {
        self.pendingDestination = nil
        onOpen(pendingDestination)
      }
    }
  }

  private var pendingDestination: NotificationDestination?
  private var confirmedToken: String?
  private var authorizationTask: Task<Bool, Never>?
  private var tokenWaiters: [UUID: CheckedContinuation<String?, Never>] = [:]
  private var isRegistering = false
  private var registrationWaiters: [CheckedContinuation<Void, Never>] = []
  /// Server key → what it was last told, guarded by `serialized`.
  private var registered: [String: Registered] = [:]
  /// Earlier callback URLs seen during this run before renewal, for clearing legacy Always Notify.
  private var previousCallbacks: [String: Set<String>] = [:]
  /// Legacy Always Notify sessions waiting for this server's native registration to finish.
  private var pendingLegacySessions: [String: Set<String>] = [:]
  /// Legacy Always Notify sessions already checked in this run (`<serverKey>|<sessionID>`).
  private var checkedLegacySessions: Set<String> = []
  @Shared(.keychain("session-notification-callbacks")) private var saved = Saved()
  @Shared(.savedServers) private var savedServers: [OpenCodeServer]
  @Shared(.savedServer) private var savedServer: OpenCodeServer?
  @Shared(.mutedSessionKeys) private var mutedSessionKeys: Set<String>

  /// A device `ref` whose `DELETE` failed when its server was removed. Holds no
  /// credentials or callback URL: only the random `ref`, the callback's expiry,
  /// and normalized origins so re-adding the server reuses the same `deviceID`
  /// instead of creating a second registration.
  nonisolated struct RetiredRef: Codable, Equatable, Sendable {
    var ref: String
    var expiresAt: Date
    var origins: [String]
  }

  nonisolated struct Saved: Codable, Equatable, Sendable {
    /// Server persistence ID → its random ref.
    var refs: [String: String] = [:]
    /// Server persistence ID → its current callback.
    var callbacks: [String: Callback] = [:]
    /// Server persistence ID → this device's choice, where saved.
    var settings: [String: PushSetting] = [:]
    /// Refs from removed servers whose `DELETE` failed, kept until their callback expires.
    var retired: [RetiredRef] = []

    init(
      refs: [String: String] = [:],
      callbacks: [String: Callback] = [:],
      settings: [String: PushSetting] = [:],
      retired: [RetiredRef] = []
    ) {
      self.refs = refs
      self.callbacks = callbacks
      self.settings = settings
      self.retired = retired
    }

    /// Earlier builds omitted `settings` and `retired`.
    init(from decoder: any Decoder) throws {
      let container = try decoder.container(keyedBy: CodingKeys.self)
      refs = try container.decodeIfPresent([String: String].self, forKey: .refs) ?? [:]
      callbacks = try container.decodeIfPresent([String: Callback].self, forKey: .callbacks) ?? [:]
      settings = try container.decodeIfPresent([String: PushSetting].self, forKey: .settings) ?? [:]
      retired = try container.decodeIfPresent([RetiredRef].self, forKey: .retired) ?? []
    }

    /// The server's ref, reusing an unexpired retired ref for the same origin
    /// or making a new one when it has none.
    mutating func ref(for key: String, now: Date = Date()) -> String {
      if let ref = refs[key] { return ref }
      if let reused = matchingRetiredRef(origins: SessionNotifications.origins(forServerKey: key), now: now) {
        refs[key] = reused
        return reused
      }
      let ref = UUID().uuidString.lowercased()
      refs[key] = ref
      return ref
    }

    mutating func matchingRetiredRef(origins: Set<String>, now: Date) -> String? {
      retired.removeAll { $0.expiresAt <= now }
      guard !origins.isEmpty else { return nil }
      let inUse = Set(refs.values)
      for entry in retired where !inUse.contains(entry.ref) {
        if entry.origins.contains(where: { origins.contains($0) }) {
          return entry.ref
        }
      }
      return nil
    }
  }

  nonisolated struct Callback: Codable, Equatable, Sendable {
    var url: URL
    var expiresAt: Date
    var token: String
    var environment: String
    /// Public only. If a backup restores the callback without its device-only key,
    /// mint a fresh callback rather than trying to rebind the existing one.
    var phonePublicKey: String?

    func isReusable(token: String, environment: String, publicKey: String, relay: URL?, now: Date) -> Bool {
      self.token == token
        && self.environment == environment
        && phonePublicKey == publicKey
        && expiresAt.timeIntervalSince(now) > 3 * 24 * 60 * 60
        && SessionNotifications.isEncryptedCallback(url, relay: relay)
    }
  }

  init(
    relayURL: URL? = SessionNotifications.relayURL,
    environment: String? = SessionNotifications.environment,
    requestRemoteNotifications: @escaping @MainActor () -> Void = { UIApplication.shared.registerForRemoteNotifications() },
    mint: @escaping @Sendable (_ token: String, _ environment: String, _ ref: String) async -> Minted? = {
      await SessionNotifications.mint(token: $0, environment: $1, ref: $2)
    },
    readPermission: (@Sendable () async -> NotificationPermission)? = nil,
    now: @escaping @Sendable () -> Date = { Date() },
    ledgerDefaults: @escaping () -> UserDefaults? = { AppBadgeLedger.groupDefaults },
    removeDeliveredForServer: @escaping @Sendable (String) async -> Void = { await DeliveredNotifications.removeServer(ref: $0) },
    removeDeliveredKeys: @escaping @Sendable (Set<String>, [String]) async -> Void = {
      await DeliveredNotifications.remove(keys: $0, requestIDs: $1)
    },
    postSendFailure: @escaping @Sendable (String, NotificationContent.Verified) async -> Void = {
      await SessionNotifications.showSendFailure(title: $0, verified: $1)
    }
  ) {
    self.relay = relayURL
    self.apnsEnvironment = environment
    self.requestRemoteNotifications = requestRemoteNotifications
    self.mintCallback = mint
    self.readPermission = readPermission
    self.now = now
    self.ledgerDefaults = ledgerDefaults
    self.removeDeliveredForServer = removeDeliveredForServer
    self.removeDeliveredKeys = removeDeliveredKeys
    self.postSendFailure = postSendFailure
    // A scene coming back active is the one hint that the person changed the
    // badge's permission in Settings: look at it again next time.
    _ = NotificationCenter.default.addObserver(
      forName: UIScene.didActivateNotification, object: nil, queue: .main
    ) { [weak self] _ in
      Task { @MainActor in self?.badgeAuthorization.refresh() }
    }
  }

  /// How a notification arriving in the foreground shows.
  func presentation(for envelope: NotificationContent.Envelope?, isRemote: Bool = true) async -> UNNotificationPresentationOptions {
    guard isRemote else { return [.banner, .sound, .list] }
    guard let envelope else { return [.banner, .sound, .list] }
    guard let verified = await keys.verify(envelope) else { return [] }
    if verified.message.type == "clear" { return [] }
    let key = verified.message.ledgerKey(ref: verified.ref)
    if PushLedger.load(from: ledgerDefaults()).isStale(key: key, time: verified.message.time) {
      return []
    }
    return DeliveredNotifications.presentation(
      sessionID: verified.message.sessionID,
      visibleSessionID: visibleSessionID,
      mode: InAppNoticeSettings.liveValue.mode().effective(showsDrawerLabel: showsDrawerLabel)
    )
  }

  func permissionStatus() async -> NotificationPermission {
    if let readPermission { return await readPermission() }
    let settings = await UNUserNotificationCenter.current().notificationSettings()
    switch settings.authorizationStatus {
    case .notDetermined: return .notDetermined
    case .authorized, .provisional, .ephemeral: return .enabled
    default: return .disabled
    }
  }

  func requestPermission() async -> NotificationPermission {
    if await permissionStatus() == .notDetermined {
      if authorizationTask == nil {
        authorizationTask = Task { [weak self] in
          defer { self?.authorizationTask = nil }
          return (try? await UNUserNotificationCenter.current().requestAuthorization(options: Self.authorizationOptions)) == true
        }
      }
      _ = await authorizationTask?.value
    }
    let status = await permissionStatus()
    if status == .enabled { requestRemoteNotifications() }
    badgeAuthorization.refresh()
    return status
  }

  /// Alerts and sounds for pushes, and the icon's badge for what Catch Up holds.
  nonisolated static let authorizationOptions: UNAuthorizationOptions = [.alert, .sound, .badge]

  private lazy var badgeAuthorization = BadgeAuthorization(
    settings: {
      let settings = await UNUserNotificationCenter.current().notificationSettings()
      return (settings.authorizationStatus, settings.badgeSetting)
    },
    request: { _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: SessionNotifications.authorizationOptions) }
  )

  /// Adds the badge to a permission granted before the app asked for it.
  func includeBadges() async {
    await badgeAuthorization.include()
  }

  /// The notification center's badge answer may have changed.
  func refreshBadgeAuthorization() {
    badgeAuthorization.refresh()
  }

  /// The random `ref` a server's pushes carry; nil until created.
  func savedRef(forServerKey key: String) -> String? {
    saved.refs[key]
  }

  /// The random `ref` a server's pushes carry, made and saved the first time
  /// it's asked for, so the badge ledger and the callback minted later seal
  /// the same one.
  func ref(forServerKey key: String) -> String {
    let currentDate = now()
    return $saved.withLock { $0.ref(for: key, now: currentDate) }
  }

  func setting(forServerKey key: String) -> PushSetting {
    saved.settings[key] ?? PushSetting()
  }

  /// Tells `server` the choice, then saves it; off removes this device from it.
  /// Returns false when the server couldn't be told.
  func setSetting(server: OpenCodeServer, _ setting: PushSetting) async -> Bool {
    let key = server.persistenceID
    return await serialized {
      let told = await tell(server: server, key: key, setting: setting, force: true)
      if told {
        $saved.withLock { $0.settings[key] = setting }
      }
      return told
    }
  }

  /// Registers this device with `server` at its saved level, when notifications
  /// are on and allowed. An unchanged registration isn't repeated for a day.
  func register(server: OpenCodeServer) async {
    let key = server.persistenceID
    await serialized {
      let current = setting(forServerKey: key)
      if current.isOn {
        _ = await tell(server: server, key: key, setting: current, force: false)
      }
    }
  }

  /// Whether `server` supports built-in push; nil when it couldn't be asked.
  func isOffered(server: OpenCodeServer) async -> Bool? {
    try? await openCodeClient.offersPush(server)
  }

  /// Makes this device's silenced sessions on `server` match `mutedSessionKeys`.
  func syncMuted(server: OpenCodeServer) async {
    let key = server.persistenceID
    guard let ref = savedRef(forServerKey: key), setting(forServerKey: key).isOn else { return }
    await serialized {
      await syncMutedLocked(server: server, key: key, ref: ref)
    }
  }

  /// Removes leftover `Always Notify` metadata on `sessionIDs` that points at
  /// this device's callback, once native push is registered on `server`.
  func clearLegacyAlwaysNotify(server: OpenCodeServer, sessionIDs: [String]) async {
    guard !sessionIDs.isEmpty else { return }
    let key = server.persistenceID
    await serialized {
      pendingLegacySessions[key, default: []].formUnion(sessionIDs)
      if registered[key] != nil {
        await drainLegacyAlwaysNotify(server: server, key: key)
      }
    }
  }

  /// Moves a server's `ref`, callback and setting to a new `persistenceID` when
  /// re-pairing or editing keeps the same server. Its Keychain key is stored by
  /// `ref`, so it stays intact, and clearing `registered` makes the next connect
  /// re-register under the same `deviceID`. If `newKey` already has its own `ref`,
  /// the old entry is unregistered and forgotten instead.
  func move(from old: OpenCodeServer, to newKey: String) async {
    let oldKey = old.persistenceID
    guard oldKey != newKey else { return }
    await serialized {
      if saved.refs[newKey] != nil {
        await unregisterLocked(old)
        await forgetLocked(oldKey)
        return
      }
      registered.removeValue(forKey: oldKey)
      registered.removeValue(forKey: newKey)
      if let previous = previousCallbacks.removeValue(forKey: oldKey) {
        previousCallbacks[newKey, default: []].formUnion(previous)
      }
      if let pending = pendingLegacySessions.removeValue(forKey: oldKey) {
        pendingLegacySessions[newKey, default: []].formUnion(pending)
      }
      $saved.withLock {
        $0.refs[newKey] = $0.refs.removeValue(forKey: oldKey)
        $0.callbacks[newKey] = $0.callbacks.removeValue(forKey: oldKey)
        if let setting = $0.settings.removeValue(forKey: oldKey), $0.settings[newKey] == nil {
          $0.settings[newKey] = setting
        }
      }
    }
  }

  /// Sends `DELETE` for a server being removed. If the server can't be reached,
  /// remembers only its `ref`, origins and callback expiry (no credentials) so
  /// re-adding the server reuses the same `deviceID` instead of registering twice.
  func unregister(server: OpenCodeServer) async {
    await serialized {
      await unregisterLocked(server)
    }
  }

  /// Forgets a removed server's ref, callback, choice, key and delivered notifications.
  func forget(serverKey: String) async {
    await serialized {
      await forgetLocked(serverKey)
    }
  }

  private func unregisterLocked(_ server: OpenCodeServer) async {
    let key = server.persistenceID
    let currentDate = now()
    if saved.retired.contains(where: { $0.expiresAt <= currentDate }) {
      $saved.withLock { $0.retired.removeAll { $0.expiresAt <= currentDate } }
    }
    guard let ref = savedRef(forServerKey: key) else { return }
    let callback = saved.callbacks[key]
    let wasRetired = saved.retired.contains { $0.ref == ref }
    guard callback != nil || registered[key] != nil || wasRetired else { return }
    do {
      try await openCodeClient.removePushDevice(server, ref)
      registered.removeValue(forKey: key)
      if wasRetired {
        $saved.withLock { $0.retired.removeAll { $0.ref == ref } }
      }
    } catch {
      // 404 means the server has no built-in push route, so nothing is registered.
      if (error as? OpenCodeClientError)?.statusCode == 404 {
        if wasRetired { $saved.withLock { $0.retired.removeAll { $0.ref == ref } } }
        return
      }
      guard let callback, callback.expiresAt > currentDate else { return }
      let origins = Self.origins(of: server).sorted()
      guard !origins.isEmpty else { return }
      $saved.withLock {
        $0.retired.removeAll { $0.ref == ref }
        $0.retired.append(RetiredRef(ref: ref, expiresAt: callback.expiresAt, origins: origins))
      }
      AppLog.app.info("Push device removal failed; keeping ref until callback expires")
    }
  }

  private func forgetLocked(_ serverKey: String) async {
    registered.removeValue(forKey: serverKey)
    previousCallbacks.removeValue(forKey: serverKey)
    pendingLegacySessions.removeValue(forKey: serverKey)
    let ref = saved.refs[serverKey]
    let currentDate = now()
    $saved.withLock {
      $0.refs[serverKey] = nil
      $0.callbacks[serverKey] = nil
      $0.settings[serverKey] = nil
      $0.retired.removeAll { $0.expiresAt <= currentDate }
    }
    if let ref {
      try? await keys.remove(ref)
      await removeDeliveredForServer(ref)
    }
  }

  private func tell(server: OpenCodeServer, key: String, setting: PushSetting, force: Bool) async -> Bool {
    do {
      if setting.isOn {
        return try await registerLocked(server: server, key: key, level: setting.level, force: force)
      }
      let currentDate = now()
      let ref = savedRef(forServerKey: key)
        ?? $saved.withLock { $0.matchingRetiredRef(origins: Self.origins(of: server), now: currentDate) }
      if let ref {
        try await openCodeClient.removePushDevice(server, ref)
        if saved.retired.contains(where: { $0.ref == ref }) {
          $saved.withLock { $0.retired.removeAll { $0.ref == ref } }
        }
      }
      registered.removeValue(forKey: key)
      return true
    } catch is CancellationError {
      return false
    } catch {
      AppLog.app.info("Push device not updated")
      return false
    }
  }

  nonisolated static func origins(of server: OpenCodeServer) -> Set<String> {
    Set(server.candidateURLs.compactMap(OpenCodeServer.origin))
  }

  nonisolated static func origins(forServerKey key: String) -> Set<String> {
    var result = Set<String>()
    for part in key.split(separator: "|") {
      if let origin = OpenCodeServer.origin(String(part)) {
        result.insert(origin)
      }
    }
    return result
  }

  private func registerLocked(server: OpenCodeServer, key: String, level: PushLevel, force: Bool) async throws -> Bool {
    guard let environment = apnsEnvironment, let relay else { return false }
    guard await permissionStatus() == .enabled, !Task.isCancelled else { return false }
    requestRemoteNotifications()
    guard let token = await waitForToken(), !Task.isCancelled else { return false }
    let ref = ref(forServerKey: key)
    let publicKey = try await keys.prepare(ref)
    guard !Task.isCancelled, saved.refs[key] == ref else { return false }

    let currentDate = now()
    let callback: Callback
    if let cached = saved.callbacks[key],
       cached.isReusable(token: token, environment: environment, publicKey: publicKey, relay: relay, now: currentDate) {
      callback = cached
    } else {
      if let old = saved.callbacks[key] {
        previousCallbacks[key, default: []].insert(old.url.absoluteString)
      }
      guard let minted = await mintCallback(token, environment, ref),
            !Task.isCancelled, confirmedToken == token, saved.refs[key] == ref else { return false }
      let made = Callback(url: minted.url, expiresAt: minted.expiresAt, token: token, environment: environment, phonePublicKey: publicKey)
      $saved.withLock { $0.callbacks[key] = made }
      callback = made
    }

    if !force, let last = registered[key],
       last.callbackURL == callback.url, last.level == level, last.checkAt > currentDate {
      return true
    }

    let expiresAtMs = Int64(callback.expiresAt.timeIntervalSince1970 * 1000)
    let deviceName = UIDevice.current.model
    let serverKey = try await openCodeClient.registerPushDevice(
      server, ref, callback.url, expiresAtMs, publicKey, deviceName, level.rawValue
    )
    guard !Task.isCancelled, saved.refs[key] == ref else { return false }
    try await keys.establish(ref, serverKey)
    if saved.retired.contains(where: { $0.ref == ref }) {
      $saved.withLock { $0.retired.removeAll { $0.ref == ref } }
    }
    registered[key] = Registered(callbackURL: callback.url, level: level, checkAt: now().addingTimeInterval(86_400))
    AppLog.app.info("Push device registered")
    await syncMutedLocked(server: server, key: key, ref: ref)
    await drainLegacyAlwaysNotify(server: server, key: key)
    return true
  }

  private func syncMutedLocked(server: OpenCodeServer, key: String, ref: String) async {
    guard let told = try? await openCodeClient.mutedPushSessions(server, ref) else { return }
    let prefix = "\(key)|"
    var muted = Set<String>()
    for mutedKey in mutedSessionKeys where mutedKey.hasPrefix(prefix) {
      muted.insert(String(mutedKey.dropFirst(prefix.count)))
    }
    do {
      for sessionID in muted.subtracting(told).sorted() {
        try await openCodeClient.setPushSessionMuted(server, ref, sessionID, true)
      }
      for sessionID in told.subtracting(muted).sorted() {
        try await openCodeClient.setPushSessionMuted(server, ref, sessionID, false)
      }
    } catch {
      AppLog.app.info("Muted sessions not synced")
    }
  }

  private func drainLegacyAlwaysNotify(server: OpenCodeServer, key: String) async {
    guard let ids = pendingLegacySessions.removeValue(forKey: key), !ids.isEmpty else { return }
    var urls = previousCallbacks[key] ?? []
    if let current = saved.callbacks[key]?.url.absoluteString {
      urls.insert(current)
    }
    guard !urls.isEmpty else { return }
    for sessionID in ids.sorted() {
      let marker = "\(key)|\(sessionID)"
      if checkedLegacySessions.contains(marker) { continue }
      do {
        try await openCodeClient.clearLegacyAlwaysNotify(server, sessionID, urls)
        checkedLegacySessions.insert(marker)
      } catch {
        AppLog.app.debug("Legacy Always Notify metadata not cleared")
      }
    }
  }

  private func serialized<T>(_ work: @MainActor () async -> T) async -> T {
    if isRegistering {
      await withCheckedContinuation { continuation in
        registrationWaiters.append(continuation)
      }
    } else {
      isRegistering = true
    }
    defer {
      if registrationWaiters.isEmpty {
        isRegistering = false
      } else {
        let next = registrationWaiters.removeFirst()
        next.resume()
      }
    }
    return await work()
  }

  func didRegister(deviceToken: Data) {
    guard !deviceToken.isEmpty else { return }
    let token = deviceToken.map { String(format: "%02x", $0) }.joined()
    let previous = confirmedToken
    confirmedToken = token
    finishTokenWaiters(with: token)
    // A token rotation mid-run re-registers servers already registered in this run.
    if let previous, previous != token, !registered.isEmpty {
      let keysToRefresh = Array(registered.keys)
      registered.removeAll()
      let known = knownServers()
      for key in keysToRefresh {
        if let server = known.first(where: { $0.persistenceID == key }) {
          Task { @MainActor [weak self] in
            await self?.register(server: server)
          }
        }
      }
    }
  }

  func registrationFailed() {
    confirmedToken = nil
    finishTokenWaiters(with: nil)
    AppLog.app.debug("Remote notification registration unavailable")
  }

  /// A push's authenticated message, decrypted off the main actor.
  func verify(_ envelope: NotificationContent.Envelope) async -> NotificationContent.Verified? {
    await keys.verify(envelope)
  }

  /// Handles a silent background push (`content-available: 1`), such as a `clear`.
  func handleSilentPush(_ envelope: NotificationContent.Envelope?) async -> UIBackgroundFetchResult {
    guard let envelope,
          let verified = await keys.verify(envelope) else { return .noData }
    let message = verified.message
    guard message.type == "clear", message.version == 1 else { return .noData }
    let nowMs = Int64(now().timeIntervalSince1970 * 1000)
    let defaults = ledgerDefaults()
    var removedKeys = Set<String>()
    var removedRequestIDs: [String] = []
    for id in message.ids {
      let key = "\(verified.ref):\(id)"
      let outcome = PushLedger.update(in: defaults) { ledger in
        ledger.clear(key: key, time: message.time, now: nowMs)
      }
      if outcome.remove {
        removedKeys.insert(key)
        removedRequestIDs.append(contentsOf: outcome.requestIDs)
      }
    }
    if !removedKeys.isEmpty || !removedRequestIDs.isEmpty {
      await removeDeliveredKeys(removedKeys, removedRequestIDs)
    }
    AppLog.app.info("Push clear ids=\(message.ids.count) removed=\(removedKeys.count)")
    return .newData
  }

  /// Sends a notification action (permission reply, typed question answer, or
  /// session reply) without opening the app. Posts a local failure notice if it
  /// couldn't reach the server.
  @discardableResult
  func handleAction(
    identifier: String,
    userText: String?,
    verified: NotificationContent.Verified
  ) async -> ActionOutcome {
    guard let server = server(forRef: verified.ref) else {
      await postSendFailure(verified.message.title ?? NotificationContent.placeholderTitle, verified)
      return .failed
    }
    let client = openCodeClient
    let trimmed = userText?.trimmingCharacters(in: .whitespacesAndNewlines)
    let outcome = await withTaskGroup(of: ActionOutcome.self) { group in
      group.addTask {
        await Self.sendAction(identifier: identifier, text: trimmed, message: verified.message, server: server, client: client)
      }
      group.addTask {
        try? await Task.sleep(for: .seconds(9))
        return .failed
      }
      let first = await group.next() ?? .failed
      group.cancelAll()
      return first
    }
    AppLog.app.info("Push action \(identifier) outcome=\(String(describing: outcome))")
    if outcome == .failed {
      await postSendFailure(verified.message.title ?? NotificationContent.placeholderTitle, verified)
    }
    return outcome
  }

  private nonisolated static func sendAction(
    identifier: String,
    text: String?,
    message: PushMessage,
    server: OpenCodeServer,
    client: OpenCodeClient
  ) async -> ActionOutcome {
    do throws(OpenCodeClientError) {
      switch identifier {
      case NotificationContent.ActionID.allow,
           NotificationContent.ActionID.alwaysAllow,
           NotificationContent.ActionID.deny:
        guard let permission = message.permission, !permission.truncated else { return .failed }
        let reply: OpenCodePermissionReply
        switch identifier {
        case NotificationContent.ActionID.allow: reply = .once
        case NotificationContent.ActionID.alwaysAllow: reply = .always
        default: reply = .reject
        }
        guard permission.decisions.contains(reply.rawValue) else { return .failed }
        try await client.replyPermission(server, permission.replySessionID, permission.requestID, reply, nil)

      case NotificationContent.ActionID.answer:
        guard let form = message.form, form.inlineReply, form.fieldCount == 1,
              form.fields.count == 1, let field = form.fields.first,
              field.type == "string", field.custom,
              let text, !text.isEmpty else { return .failed }
        try await client.replyForm(server, form.replySessionID, form.formID, [field.key: .string(text)])

      case NotificationContent.ActionID.reply:
        guard let sessionID = message.sessionID, let text, !text.isEmpty else { return .failed }
        _ = try await client.sendPromptConfirming(server, sessionID, text, .steer)

      default:
        return .failed
      }
      return .sent
    } catch {
      if error.statusCode == 404 || error.statusCode == 409 { return .gone }
      AppLog.app.notice("Push action failed: \(error.logSummary)")
      return .failed
    }
  }

  private nonisolated static func showSendFailure(title: String, verified: NotificationContent.Verified) async {
    let content = UNMutableNotificationContent()
    content.title = title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? NotificationContent.placeholderTitle : title
    content.body = "Couldn’t send. Tap to open the session."
    content.sound = .default
    content.userInfo = ["opencode": ["v": 2, "ref": verified.ref, "box": verified.box]]
    if let sessionID = verified.message.sessionID {
      content.threadIdentifier = "\(verified.ref):\(sessionID)"
    }
    let id = "opencode.failed.\(verified.message.ledgerKey(ref: verified.ref))"
    let request = UNNotificationRequest(identifier: id, content: content, trigger: nil)
    try? await UNUserNotificationCenter.current().add(request)
  }

  /// The saved server a push's `ref` belongs to.
  func server(forRef ref: String) -> OpenCodeServer? {
    guard let key = saved.refs.first(where: { $0.value == ref })?.key else { return nil }
    return knownServers().first { $0.persistenceID == key }
  }

  private func knownServers() -> [OpenCodeServer] {
    savedServers + (savedServer.map { [$0] } ?? [])
  }

  /// Routes a tapped notification's `ref` to the server it was minted for.
  func open(ref: String, sessionID: String) {
    guard let serverKey = saved.refs.first(where: { $0.value == ref })?.key else { return }
    let destination = NotificationDestination(serverKey: serverKey, sessionID: sessionID)
    guard destination.isValid else { return }
    if let onOpen { onOpen(destination) } else { pendingDestination = destination }
  }

  private func waitForToken() async -> String? {
    if let confirmedToken { return confirmedToken }
    let id = UUID()
    return await withTaskCancellationHandler {
      await withCheckedContinuation { continuation in
        guard !Task.isCancelled else {
          continuation.resume(returning: nil)
          return
        }
        tokenWaiters[id] = continuation
        Task { [weak self] in
          try? await Task.sleep(for: .seconds(10))
          self?.tokenWaiters.removeValue(forKey: id)?.resume(returning: nil)
        }
      }
    } onCancel: {
      Task { @MainActor [weak self] in
        self?.tokenWaiters.removeValue(forKey: id)?.resume(returning: nil)
      }
    }
  }

  private func finishTokenWaiters(with token: String?) {
    let waiters = tokenWaiters.values
    tokenWaiters.removeAll()
    for waiter in waiters { waiter.resume(returning: token) }
  }

  /// Only a `/v2/notify/<token>` URL on the relay's own HTTPS origin, with no
  /// user, password, query or fragment, is ever given to a server as a callback.
  nonisolated static func isEncryptedCallback(_ url: URL, relay: URL? = relayURL) -> Bool {
    guard let relay, let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
          parts.scheme == "https", parts.host?.lowercased() == relay.host()?.lowercased(),
          (parts.port ?? 443) == (relay.port ?? 443), parts.user == nil, parts.password == nil,
          parts.query == nil, parts.fragment == nil else { return false }
    let prefix = "/v2/notify/"
    guard parts.percentEncodedPath.hasPrefix(prefix) else { return false }
    let token = parts.percentEncodedPath.dropFirst(prefix.count).utf8
    return (1...1024).contains(token.count) && token.allSatisfy {
      (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 95
    }
  }

  /// `POST /v2/register` on the relay. Fails within three seconds, never follows
  /// a redirect, and sends nothing but the token, environment, and ref.
  @concurrent
  nonisolated private static func mint(token: String, environment: String, ref: String) async -> Minted? {
    nonisolated struct Input: Encodable { var token: String; var environment: String; var ref: String }
    nonisolated struct Output: Decodable { var callbackURL: URL; var expiresAt: Date }
    guard let relayURL, let body = try? JSONEncoder().encode(Input(token: token, environment: environment, ref: ref))
    else { return nil }
    var request = URLRequest(url: relayURL.appending(path: "v2/register"), cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 3)
    request.httpMethod = "POST"
    request.httpBody = body
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    let configuration = URLSessionConfiguration.ephemeral
    configuration.timeoutIntervalForResource = 3
    configuration.waitsForConnectivity = false
    configuration.urlCredentialStorage = nil
    configuration.httpCookieStorage = nil
    let session = URLSession(configuration: configuration, delegate: NoRedirects(), delegateQueue: nil)
    defer { session.invalidateAndCancel() }
    do {
      let (data, response) = try await session.data(for: request)
      guard let response = response as? HTTPURLResponse, response.statusCode == 200 else { return nil }
      let decoder = JSONDecoder()
      decoder.dateDecodingStrategy = .iso8601withFractionalSeconds
      let output = try decoder.decode(Output.self, from: data)
      guard isEncryptedCallback(output.callbackURL, relay: relayURL), output.expiresAt > Date() else { return nil }
      return Minted(url: output.callbackURL, expiresAt: output.expiresAt)
    } catch {
      // Never log the token, the callback URL, or the response.
      AppLog.app.debug("Notification relay unavailable")
      return nil
    }
  }

  nonisolated private final class NoRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(
      _ session: URLSession, task: URLSessionTask,
      willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
      completionHandler: @escaping (URLRequest?) -> Void
    ) {
      completionHandler(nil)
    }
  }
}

nonisolated private extension JSONDecoder.DateDecodingStrategy {
  /// The relay writes `Date.toISOString()`, which carries milliseconds.
  static let iso8601withFractionalSeconds = custom { decoder in
    let value = try decoder.singleValueContainer().decode(String.self)
    if let date = try? Date(value, strategy: .iso8601.year().month().day().time(includingFractionalSeconds: true)) { return date }
    if let date = try? Date(value, strategy: .iso8601) { return date }
    throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Invalid date"))
  }
}

/// The notification center calls these on the main thread and its completion
/// handlers must be called there too: a `nonisolated async` variant finishes
/// on a background executor and UIKit aborts the launch (TestFlight 169).
/// Keychain work awaits off the main actor; the handlers still run on it.
final class NotificationAppDelegate: NSObject, UIApplicationDelegate, @preconcurrency UNUserNotificationCenterDelegate {
  func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
  ) -> Bool {
    let center = UNUserNotificationCenter.current()
    center.delegate = self
    center.setNotificationCategories(NotificationContent.categories())
    return true
  }

  /// A quick action that launched the app arrives here; one tapped while it
  /// runs reaches `SystemSceneDelegate`.
  func application(
    _ application: UIApplication,
    configurationForConnecting connectingSceneSession: UISceneSession,
    options: UIScene.ConnectionOptions
  ) -> UISceneConfiguration {
    if let action = options.shortcutItem?.systemAction {
      SystemActionInbox.shared.post(action)
    }
    // A window opened on a session (Multiple Windows on iPad).
    SceneWindows.noteConnecting(options.userActivities)
    let configuration = UISceneConfiguration(name: nil, sessionRole: connectingSceneSession.role)
    configuration.delegateClass = SystemSceneDelegate.self
    return configuration
  }

  func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
    SessionNotifications.shared.didRegister(deviceToken: deviceToken)
  }

  func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: any Error) {
    SessionNotifications.shared.registrationFailed()
  }

  func application(
    _ application: UIApplication,
    didReceiveRemoteNotification userInfo: [AnyHashable: Any],
    fetchCompletionHandler completionHandler: @escaping (UIBackgroundFetchResult) -> Void
  ) {
    let envelope = NotificationContent.Envelope(userInfo)
    Task { @MainActor in
      let result = await SessionNotifications.shared.handleSilentPush(envelope)
      completionHandler(result)
    }
  }

  func userNotificationCenter(
    _ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
    withCompletionHandler completionHandler: @escaping () -> Void
  ) {
    let actionID = response.actionIdentifier
    if actionID == UNNotificationDismissActionIdentifier { return completionHandler() }
    let request = response.notification.request
    let isOpen = actionID == UNNotificationDefaultActionIdentifier || actionID == NotificationContent.ActionID.open
    // The share sheet's "sent" notification opens the session it sent to,
    // through the same router as links and quick actions.
    if isOpen, !(request.trigger is UNPushNotificationTrigger),
       let share = ShareConversation.destination(in: request.content.userInfo) {
      SystemActionInbox.shared.post(SystemAction(serverKey: share.serverKey, destination: .session(share.sessionID)))
      return completionHandler()
    }
    guard let envelope = NotificationContent.Envelope(request.content.userInfo) else { return completionHandler() }
    let userText = (response as? UNTextInputNotificationResponse)?.userText
    Task { @MainActor in
      defer { completionHandler() }
      guard let verified = await SessionNotifications.shared.verify(envelope) else { return }
      if isOpen {
        if let sessionID = verified.message.sessionID {
          SessionNotifications.shared.open(ref: verified.ref, sessionID: sessionID)
        }
      } else {
        await SessionNotifications.shared.handleAction(identifier: actionID, userText: userText, verified: verified)
      }
    }
  }

  func userNotificationCenter(
    _ center: UNUserNotificationCenter, willPresent notification: UNNotification,
    withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
  ) {
    let request = notification.request
    let isRemote = request.trigger is UNPushNotificationTrigger
    let envelope = NotificationContent.Envelope(request.content.userInfo)
    Task { @MainActor in
      completionHandler(await SessionNotifications.shared.presentation(for: envelope, isRemote: isRemote))
    }
  }
}
