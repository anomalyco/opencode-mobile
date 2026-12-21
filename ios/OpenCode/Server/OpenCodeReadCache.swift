import Foundation

actor OpenCodeReadCache {
  static let shared = OpenCodeReadCache()
  /// `model.updated` / `provider.updated` SSE events, server-version changes,
  /// and stream reconnects older than 30 s invalidate this cache, so a 5-minute
  /// TTL avoids re-fetching 4 catalog endpoints on every session switch.
  private static let modelCatalogLifetime: Duration = .seconds(300)
  private var modelCatalogs: [String: (catalog: OpenCodeModelCatalog, storedAt: ContinuousClock.Instant)] = [:]
  private var modelCatalogGenerations: [String: UInt64] = [:]

  /// `GET /api/project` embeds inline SVG icons (~600 KB+ on large servers) and
  /// rarely changes on `executionEnded`. Kept for 5 minutes, updated live on
  /// `projectUpdated`, invalidated on server-version changes or reconnects older
  /// than 30 s, and refetched immediately if a session names an unknown project.
  private static let projectsLifetime: Duration = .seconds(300)
  private var projects: [String: (items: [OpenCodeProject], storedAt: ContinuousClock.Instant)] = [:]
  private var projectGenerations: [String: UInt64] = [:]

  private var versions: [String: String] = [:]

  func serverVersion(_ serverID: String) -> String? { versions[serverID] }

  func storeServerVersion(_ version: String, for serverID: String) {
    if let previous = versions.updateValue(version, forKey: serverID), previous != version {
      forgetModelCatalogs(serverID: serverID)
      forgetProjects(serverID: serverID)
    }
  }

  func projectsOrGeneration(
    for serverID: String,
    now: ContinuousClock.Instant = .now
  ) -> (items: [OpenCodeProject]?, generation: UInt64) {
    let generation = projectGenerations[serverID, default: 0]
    guard let entry = projects[serverID], entry.storedAt.duration(to: now) < Self.projectsLifetime else {
      return (nil, generation)
    }
    return (entry.items, generation)
  }

  func projectsGeneration(for serverID: String) -> UInt64 {
    projectGenerations[serverID, default: 0]
  }

  /// An empty list is not cached so cold servers and empty fixtures retry normally.
  /// When `generation` is supplied, a fetch started before an invalidation or
  /// `projectUpdated` upsert will not overwrite the newer cache state.
  @discardableResult
  func storeProjects(
    _ items: [OpenCodeProject],
    for serverID: String,
    generation: UInt64? = nil,
    now: ContinuousClock.Instant = .now
  ) -> Bool {
    if let generation, projectGenerations[serverID, default: 0] != generation { return false }
    projects[serverID] = items.isEmpty ? nil : (items, now)
    return true
  }

  func upsertProject(_ project: OpenCodeProject, for serverID: String) {
    projectGenerations[serverID, default: 0] &+= 1
    guard var entry = projects[serverID] else { return }
    if let index = entry.items.firstIndex(where: { $0.id == project.id }) {
      entry.items[index] = project
    } else {
      entry.items.append(project)
    }
    projects[serverID] = entry
  }

  func forgetProjects(serverID: String, onlyOlderThan minAge: Duration? = nil, now: ContinuousClock.Instant = .now) {
    if let entry = projects[serverID] {
      if let minAge, entry.storedAt.duration(to: now) < minAge { return }
      projects[serverID] = nil
      projectGenerations[serverID, default: 0] &+= 1
    } else if minAge == nil {
      projectGenerations[serverID, default: 0] &+= 1
    }
  }

  func modelCatalog(for key: String) -> OpenCodeModelCatalog? {
    guard let entry = modelCatalogs[key], entry.storedAt.duration(to: .now) < Self.modelCatalogLifetime else { return nil }
    return entry.catalog
  }

  func modelCatalogOrGeneration(
    for key: String,
    serverID: String
  ) -> (catalog: OpenCodeModelCatalog?, generation: UInt64) {
    (modelCatalog(for: key), modelCatalogGenerations[serverID, default: 0])
  }

  /// An empty catalog is not kept, so "No Models … then try again" can
  /// succeed once a provider is connected instead of needing a relaunch.
  /// When `generation` is supplied, a read predating `forgetModelCatalogs` is dropped.
  func storeModelCatalog(
    _ catalog: OpenCodeModelCatalog,
    for key: String,
    serverID: String? = nil,
    generation: UInt64? = nil
  ) {
    if let serverID, let generation, modelCatalogGenerations[serverID, default: 0] != generation { return }
    modelCatalogs[key] = catalog.models.isEmpty ? nil : (catalog, .now)
  }

  /// The server said its models changed (`model.updated`): every folder's
  /// next read asks it again.
  func forgetModelCatalogs(
    serverID: String,
    onlyOlderThan minAge: Duration? = nil,
    now: ContinuousClock.Instant = .now
  ) {
    let prefix = "\(serverID)|"
    var removed = false
    modelCatalogs = modelCatalogs.filter { key, entry in
      guard key.hasPrefix(prefix) else { return true }
      if let minAge, entry.storedAt.duration(to: now) < minAge { return true }
      removed = true
      return false
    }
    if minAge == nil || removed {
      modelCatalogGenerations[serverID, default: 0] &+= 1
    }
  }

  /// A session's parent never changes, so each server's confirmed `childID → parentID`
  /// links (nil for a root) are kept for the app's lifetime: a Home refresh
  /// asks `/api/session/{id}` only about sessions it has never seen.
  private static let sessionParentLimit = 4_096
  private static let missingSessionTTL: Duration = .seconds(5)
  private var sessionParents: [String: [String: String?]] = [:]
  private var missingSessions: [String: [String: ContinuousClock.Instant]] = [:]

  private struct InFlightSessionLookup {
    var id: UUID
    var waiters: [UUID: CheckedContinuation<Result<OpenCodeSession?, OpenCodeClientError>, Never>]
    var task: Task<Void, Never>
  }

  private struct ServerLookupPermitPool {
    var active = 0
    var queue: [(id: UUID, continuation: CheckedContinuation<Bool, Never>)] = []
  }

  private var inFlightSessionLookups: [String: [String: InFlightSessionLookup]] = [:]
  private var lookupPermits: [String: ServerLookupPermitPool] = [:]

  func sessionParents(for server: String) -> [String: String?] {
    sessionParents[server] ?? [:]
  }

  func sessionParent(of sessionID: String, for server: String) -> String?? {
    sessionParents[server]?[sessionID]
  }

  func storeSessionParent(_ parentID: String?, of sessionID: String, for server: String) {
    missingSessions[server]?[sessionID] = nil
    if sessionParents[server, default: [:]].count >= Self.sessionParentLimit { sessionParents[server] = [:] }
    sessionParents[server, default: [:]][sessionID] = .some(parentID)
  }

  func storeMissingSession(_ sessionID: String, for server: String, now: ContinuousClock.Instant = .now) {
    guard sessionParents[server]?[sessionID] == nil else { return }
    if missingSessions[server, default: [:]].count >= Self.sessionParentLimit { missingSessions[server] = [:] }
    missingSessions[server, default: [:]][sessionID] = now.advanced(by: Self.missingSessionTTL)
  }

  func isSessionMissing(_ sessionID: String, for server: String, now: ContinuousClock.Instant = .now) -> Bool {
    guard let expiresAt = missingSessions[server]?[sessionID] else { return false }
    if now < expiresAt { return true }
    missingSessions[server]?[sessionID] = nil
    return false
  }

  func noteActiveSnapshot(for server: String) {
    missingSessions[server] = nil
  }

  func acquireLookupPermit(server: String, limit: Int) async -> Bool {
    if Task.isCancelled { return false }
    let waiterID = UUID()
    return await withTaskCancellationHandler {
      await withCheckedContinuation { continuation in
        if Task.isCancelled {
          continuation.resume(returning: false)
          return
        }
        var pool = lookupPermits[server, default: ServerLookupPermitPool()]
        if pool.active < limit {
          pool.active += 1
          lookupPermits[server] = pool
          continuation.resume(returning: true)
        } else {
          pool.queue.append((id: waiterID, continuation: continuation))
          lookupPermits[server] = pool
        }
      }
    } onCancel: {
      Task {
        await self.cancelLookupPermit(server: server, waiterID: waiterID)
      }
    }
  }

  private func cancelLookupPermit(server: String, waiterID: UUID) {
    guard var pool = lookupPermits[server],
          let index = pool.queue.firstIndex(where: { $0.id == waiterID })
    else { return }
    let entry = pool.queue.remove(at: index)
    lookupPermits[server] = pool
    entry.continuation.resume(returning: false)
  }

  func releaseLookupPermit(server: String) {
    guard var pool = lookupPermits[server] else { return }
    if !pool.queue.isEmpty {
      let next = pool.queue.removeFirst()
      lookupPermits[server] = pool
      next.continuation.resume(returning: true)
    } else {
      pool.active = max(0, pool.active - 1)
      lookupPermits[server] = pool
    }
  }

  func lookupSession(
    server: String,
    sessionID: String,
    operation: @escaping @Sendable () async -> Result<OpenCodeSession?, OpenCodeClientError>
  ) async -> Result<OpenCodeSession?, OpenCodeClientError> {
    if Task.isCancelled {
      return .failure(OpenCodeClientError(message: "Couldn’t load active session ancestry"))
    }
    let waiterID = UUID()
    return await withTaskCancellationHandler {
      await withCheckedContinuation { continuation in
        if Task.isCancelled {
          continuation.resume(returning: .failure(OpenCodeClientError(message: "Couldn’t load active session ancestry")))
          return
        }
        if var existing = inFlightSessionLookups[server]?[sessionID] {
          existing.waiters[waiterID] = continuation
          inFlightSessionLookups[server, default: [:]][sessionID] = existing
          return
        }
        let lookupID = UUID()
        let task = Task {
          let result = await operation()
          self.completeSessionLookup(
            server: server,
            sessionID: sessionID,
            lookupID: lookupID,
            result: result
          )
        }
        inFlightSessionLookups[server, default: [:]][sessionID] = InFlightSessionLookup(
          id: lookupID,
          waiters: [waiterID: continuation],
          task: task
        )
      }
    } onCancel: {
      Task {
        await self.cancelSessionLookupWaiter(server: server, sessionID: sessionID, waiterID: waiterID)
      }
    }
  }

  private func cancelSessionLookupWaiter(server: String, sessionID: String, waiterID: UUID) {
    guard var existing = inFlightSessionLookups[server]?[sessionID],
          let continuation = existing.waiters.removeValue(forKey: waiterID)
    else { return }
    if existing.waiters.isEmpty {
      existing.task.cancel()
      inFlightSessionLookups[server]?[sessionID] = nil
    } else {
      inFlightSessionLookups[server, default: [:]][sessionID] = existing
    }
    continuation.resume(returning: .failure(OpenCodeClientError(message: "Couldn’t load active session ancestry")))
  }

  private func completeSessionLookup(
    server: String,
    sessionID: String,
    lookupID: UUID,
    result: Result<OpenCodeSession?, OpenCodeClientError>
  ) {
    guard let existing = inFlightSessionLookups[server]?[sessionID], existing.id == lookupID else { return }
    inFlightSessionLookups[server]?[sessionID] = nil
    for continuation in existing.waiters.values {
      continuation.resume(returning: result)
    }
  }
}
