import ComposableArchitecture
import Foundation
import Testing
@testable import OpenCode

struct OpenCodeReadCacheTests {
  @Test func homeSnapshotCachesNonEmptyProjectsAndRefetchesOnUnknownProjectID() async throws {
    let projectCalls = LockIsolated(0)
    let sessionProject = LockIsolated("proj_a")
    let fixture = WireFixture { request in
      switch request.route {
      case "GET /api/project":
        let count = projectCalls.withValue { $0 += 1; return $0 }
        let items = count == 1
          ? #"[{"id":"proj_a","canonical":"/a"}]"#
          : #"[{"id":"proj_a","canonical":"/a"},{"id":"proj_b","canonical":"/b"}]"#
        return .json(status: 200, body: items)
      case "GET /api/session":
        let projectID = sessionProject.value
        return .json(
          status: 200,
          body: #"{"data":[{"id":"ses_1","projectID":""# + projectID + #"","location":{"directory":"/a"},"time":{"updated":1000}}]}"#
        )
      case "GET /api/session/active":
        return .json(status: 200, body: #"{"data":{}}"#)
      default:
        return .status(404)
      }
    }
    defer { fixture.close() }

    let first = try await OpenCodeClient.liveValue.homeSnapshot(fixture.server)
    #expect(first.projects.map(\.id) == ["proj_a"])
    #expect(projectCalls.value == 1)

    // Warm cache skips GET /api/project when all sessions belong to known projects.
    let second = try await OpenCodeClient.liveValue.homeSnapshot(fixture.server)
    #expect(second.projects.map(\.id) == ["proj_a"])
    #expect(projectCalls.value == 1)

    // A live upsert is reflected in the next snapshot without refetching.
    let renamed = OpenCodeProject(id: "proj_a", name: "Renamed", directory: "/a")
    await OpenCodeReadCache.shared.upsertProject(renamed, for: fixture.server.persistenceID)
    let afterUpsert = try await OpenCodeClient.liveValue.homeSnapshot(fixture.server)
    #expect(afterUpsert.projects.first?.name == "Renamed")
    #expect(projectCalls.value == 1)

    // A session referencing a new projectID triggers an immediate refetch.
    sessionProject.setValue("proj_b")
    let third = try await OpenCodeClient.liveValue.homeSnapshot(fixture.server)
    #expect(third.projects.map(\.id) == ["proj_a", "proj_b"])
    #expect(projectCalls.value == 2)
  }

  @Test func projectsCacheRejectsStaleWriteAfterUpsertOrForget() async {
    let cache = OpenCodeReadCache()
    let serverID = "srv-\(UUID().uuidString)"
    let initial = OpenCodeProject(id: "p1", name: "Old", directory: "/a")
    let updated = OpenCodeProject(id: "p1", name: "New", directory: "/a")

    let (_, staleGen) = await cache.projectsOrGeneration(for: serverID)
    #expect(await cache.storeProjects([initial], for: serverID, generation: staleGen))
    await cache.upsertProject(updated, for: serverID)
    // A read that started before upsertProject must not overwrite the newer project.
    #expect(await !cache.storeProjects([initial], for: serverID, generation: staleGen))
    #expect(await cache.projectsOrGeneration(for: serverID).items == [updated])

    // Unconditional forget invalidates the cache and bumps generation.
    let (_, beforeForget) = await cache.projectsOrGeneration(for: serverID)
    await cache.forgetProjects(serverID: serverID)
    #expect(await !cache.storeProjects([updated], for: serverID, generation: beforeForget))
    #expect(await cache.projectsOrGeneration(for: serverID).items == nil)
  }

  @Test func modelCatalogCacheInvalidatesOnForgetReconnectAgeAndVersionChange() async {
    let cache = OpenCodeReadCache()
    let serverID = "srv-\(UUID().uuidString)"
    let key = "\(serverID)|/a"
    let model = OpenCodeModel(modelID: "m1", providerID: "prov", name: "Model 1", providerName: "Prov")
    let catalog = OpenCodeModelCatalog(models: [model], defaultModel: nil)

    // Stale generation is dropped after unconditional forget.
    let (_, staleGen) = await cache.modelCatalogOrGeneration(for: key, serverID: serverID)
    await cache.forgetModelCatalogs(serverID: serverID)
    let (_, afterForgetGen) = await cache.modelCatalogOrGeneration(for: key, serverID: serverID)
    #expect(afterForgetGen != staleGen)
    await cache.storeModelCatalog(catalog, for: key, serverID: serverID, generation: staleGen)
    #expect(await cache.modelCatalog(for: key) == nil)

    // Fresh entry survives reconnect-aged forget; old entry is evicted and bumps generation.
    await cache.storeModelCatalog(catalog, for: key, serverID: serverID, generation: afterForgetGen)
    let now = ContinuousClock.now
    await cache.forgetModelCatalogs(serverID: serverID, onlyOlderThan: .seconds(30), now: now)
    #expect(await cache.modelCatalog(for: key) == catalog)
    await cache.forgetModelCatalogs(serverID: serverID, onlyOlderThan: .seconds(30), now: now.advanced(by: .seconds(31)))
    #expect(await cache.modelCatalog(for: key) == nil)
    let (_, afterReconnectGen) = await cache.modelCatalogOrGeneration(for: key, serverID: serverID)
    #expect(afterReconnectGen != afterForgetGen)

    // Server version change also bumps generation (isolating in-flight SharedReads keys).
    await cache.storeServerVersion("1.0.0", for: serverID)
    await cache.storeModelCatalog(catalog, for: key, serverID: serverID, generation: afterReconnectGen)
    await cache.storeServerVersion("1.0.1", for: serverID)
    #expect(await cache.modelCatalog(for: key) == nil)
    let (_, afterVersionGen) = await cache.modelCatalogOrGeneration(for: key, serverID: serverID)
    #expect(afterVersionGen != afterReconnectGen)
  }

  @Test func generationKeyedSharedReadsIsolatePostInvalidationCalls() async throws {
    let reads = SharedReads<Int>(joinWindow: .seconds(5))
    let firstStarted = AsyncStream<Void>.makeStream()
    let releaseFirst = AsyncStream<Void>.makeStream()
    let calls = LockIsolated(0)

    let firstTask = Task {
      try await reads.run("srv|/a#0") { () throws(OpenCodeClientError) in
        let n = calls.withValue { $0 += 1; return $0 }
        firstStarted.continuation.yield()
        var it = releaseFirst.stream.makeAsyncIterator()
        _ = await it.next()
        return n
      }
    }
    var startedIt = firstStarted.stream.makeAsyncIterator()
    await startedIt.next()

    // A caller reading with the next generation immediately starts its own flight.
    let fresh = try await reads.run("srv|/a#1") { () throws(OpenCodeClientError) in
      calls.withValue { $0 += 1; return $0 }
    }
    #expect(fresh == 2)

    releaseFirst.continuation.yield()
    releaseFirst.continuation.finish()
    #expect(try await firstTask.value == 1)
    #expect(calls.value == 2)
  }
}