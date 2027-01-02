import BloodP2PKit
import ComposableArchitecture
import Foundation
import Testing
@testable import OpenCode

@Suite("OpenCode Link")
@MainActor
struct OpenCodeLinkTests {
  private let sampleToken = "ABEiM0RVZneImaq7zN3u_w"
  private let samplePub = String(repeating: "ab", count: 32)
  private let samplePeerID = String(repeating: "ef", count: 32)

  @Test("Pairing link decoding accepts canonical 22-char tokens, URLs, and JSON")
  func pairingLinkDecoding() {
    let bare = OpenCodePairingLink.decode("  \(sampleToken)\n")
    #expect(bare?.code == sampleToken)
    #expect(bare?.origin == "")
    #expect(bare?.hasHTTPOrigins == false)
    #expect(bare?.isPairToken == true)
    #expect(bare?.isLoopback == false)
    #expect(bare?.deepLinkURL?.absoluteString == "opencode://link#\(sampleToken)")
    #expect(bare?.replacedServers(in: []) == [])

    for raw in [
      "https://opencode.ai/link#\(sampleToken)",
      "https://opencode.ai/link/#\(sampleToken)",
      "https://opencode.ai/pair#\(sampleToken)",
      "opencode://link#\(sampleToken)",
      "opencode-ios://link#\(sampleToken)",
      "opencode://pair#\(sampleToken)",
      "opencode-ios://pair#\(sampleToken)",
    ] {
      let decoded = OpenCodePairingLink.decode(raw)
      #expect(decoded?.code == sampleToken, "\(raw)")
      #expect(decoded?.candidateOrigins.isEmpty == true, "\(raw)")
    }

    // Case-sensitive: never lowercases the token.
    let lowered = OpenCodePairingLink.decode(sampleToken.lowercased())
    #expect(lowered?.code == sampleToken.lowercased())
    #expect(lowered?.code != sampleToken)

    // Non-canonical trailing bits rejected as bare token.
    #expect(OpenCodePairingLink.decode("ABEiM0RVZneImaq7zN3u_B") == nil)

    // JSON with omitted or empty urls accepted for canonical token, rejected for legacy code.
    let jsonNoURLs = OpenCodePairingLink.decode(#"{"code":"\#(sampleToken)","name":"Studio"}"#)
    #expect(jsonNoURLs?.code == sampleToken)
    #expect(jsonNoURLs?.name == "Studio")
    #expect(jsonNoURLs?.hasHTTPOrigins == false)

    let jsonEmptyURLs = OpenCodePairingLink.decode(#"{"code":"\#(sampleToken)","urls":[]}"#)
    #expect(jsonEmptyURLs?.code == sampleToken)
    #expect(jsonEmptyURLs?.relays == [])
    #expect(OpenCodePairingLink.decode(#"{"code":"legacy-code","urls":[]}"#) == nil)

    // Optional custom relays in QR JSON are filtered, deduplicated, and capped at 16.
    let withRelays = OpenCodePairingLink.decode(#"""
      {"code":"\#(sampleToken)","relays":["wss://r1.example/ws","ws://127.0.0.1:8080/ws","wss://r1.example/ws","","https://bad.example/ws","wss://user:pass@bad.example/ws","wss://@bad.example/ws","wss://bad.example/ws#frag","wss://bad.example/a b"," wss://bad.example/ws","wss://bad.example:0/ws","wss://"]}
      """#)
    #expect(withRelays?.relays == ["wss://r1.example/ws", "ws://127.0.0.1:8080/ws"])
    #expect(withRelays?.normalizedForRedemption.relays == ["wss://r1.example/ws", "ws://127.0.0.1:8080/ws"])
    let withURLsAndRelays = OpenCodePairingLink.decode(#"""
      {"code":"\#(sampleToken)","urls":["http://127.0.0.1:4096","http://192.168.1.5:4096"],"relays":["wss://r1.example/ws"]}
      """#)
    #expect(withURLsAndRelays?.normalizedForRedemption.origin == "http://192.168.1.5:4096")
    #expect(withURLsAndRelays?.normalizedForRedemption.relays == ["wss://r1.example/ws"])
    let many = (1...20).map { #""wss://r\#($0).example/ws""# }.joined(separator: ",")
    let capped = OpenCodePairingLink.decode(#"{"code":"\#(sampleToken)","relays":[\#(many)]}"#)
    #expect(capped?.relays.count == 16)
    #expect(capped?.relays.last == "wss://r16.example/ws")

    // Legacy HTTP pairing code with URL still works.
    let legacy = OpenCodePairingLink.decode("https://box.example.com/auth/connect/legacy-code")
    #expect(legacy?.origin == "https://box.example.com")
    #expect(legacy?.code == "legacy-code")
    #expect(legacy?.isPairToken == false)

    // PendingPairing confirmation for token-only link never displays a blank host.
    if let bare {
      let pending = AppFeature.State.PendingPairing(link: bare)
      #expect(pending.title == "Link with a computer?")
      #expect(pending.message.contains("OpenCode Link"))
    }
  }

  @Test("OpenCodeServer preserves persistenceID across P2P upgrade and at(url:)")
  func serverPersistenceIDAndRouting() throws {
    let original = OpenCodeServer(
      url: "http://192.168.1.20:4096",
      username: "opencode",
      password: "secret",
      alternateURLs: ["https://box.tail1234.ts.net:4096"],
      name: "Home Box"
    )
    var upgraded = original
    upgraded.p2pPeerID = samplePub.uppercased()
    upgraded.p2pRelays = ["wss://p2p.anoma.ly/ws"]
    upgraded.p2pDeviceID = "dev_1"

    #expect(upgraded.p2pPeerID == samplePub)
    #expect(upgraded.persistenceID == original.persistenceID)
    #expect(upgraded.p2pURL == "p2p://\(samplePub)")
    #expect(upgraded.candidateURLs.first == "p2p://\(samplePub)")
    #expect(!upgraded.isP2POnly)

    let atP2P = upgraded.at(url: "p2p://\(samplePub)")
    #expect(atP2P.persistenceID == original.persistenceID)
    #expect(atP2P.isP2PURL)
    #expect(atP2P.isSecure)
    #expect(atP2P.alternateURLs.contains("http://192.168.1.20:4096"))
    #expect(atP2P.p2pDeviceID == "dev_1")
    #expect(ConnectionRoute(url: atP2P.url) == .p2p)

    let endpoint = try #require(atP2P.endpoint(path: "/api/info", query: [URLQueryItem(name: "a", value: "1")]))
    #expect(endpoint.absoluteString == "http://\(samplePub).p2p/api/info?a=1")
    #expect(ConnectionRoute(url: endpoint.absoluteString) == .p2p)

    // authorize omits Basic auth for .p2p virtual hosts while keeping custom headers.
    var withHeader = atP2P
    withHeader.headers = [.init(name: "X-Custom", value: "1")]
    var p2pReq = URLRequest(url: endpoint)
    withHeader.authorize(&p2pReq)
    #expect(p2pReq.value(forHTTPHeaderField: "Authorization") == nil)
    #expect(p2pReq.value(forHTTPHeaderField: "X-Custom") == "1")

    var httpReq = URLRequest(url: try #require(URL(string: "http://192.168.1.20:4096/api/info")))
    withHeader.authorize(&httpReq)
    #expect(httpReq.value(forHTTPHeaderField: "Authorization") != nil)

    // P2P-only server never shows raw 64-hex as displayName or host.
    let p2pOnly = OpenCodeServer(url: "p2p://\(samplePub)", username: "opencode", password: "", p2pPeerID: samplePub)
    #expect(p2pOnly.isP2POnly)
    #expect(p2pOnly.persistenceID == "opencode|p2p://\(samplePub)")
    #expect(p2pOnly.displayName == "OpenCode Server")
    #expect(p2pOnly.host == "OpenCode Link")
    #expect(p2pOnly.supersedes(upgraded))
    #expect(p2pOnly.matchesOrigin(of: endpoint))

    // Backwards-compatible decoding without P2P keys.
    let legacyJSON = Data(#"{"url":"http://10.0.0.5:4096","username":"opencode","password":"ocdev_abc"}"#.utf8)
    let decoded = try JSONDecoder().decode(OpenCodeServer.self, from: legacyJSON)
    #expect(decoded.p2pPeerID == nil)
    #expect(decoded.p2pRelays.isEmpty)
    #expect(decoded.directHTTP == false)
    #expect(decoded.usesPairingToken)
  }

  @Test("Legacy HTTP fallback matrix and terminal P2P error mapping")
  func fallbackMatrix() {
    #expect(P2pError.notFound.allowsHTTPFallback)
    #expect(P2pError.relayUnavailable("offline").allowsHTTPFallback)
    #expect(P2pError.signal(code: "rate_limited", message: "slow down").allowsHTTPFallback)
    #expect(!P2pError.codeUnavailable(.used).allowsHTTPFallback)
    #expect(!P2pError.codeUnavailable(.closed).allowsHTTPFallback)
    #expect(!P2pError.signal(code: "invalid_signature", message: "").allowsHTTPFallback)
    #expect(!P2pError.signal(code: "invalid_format", message: "").allowsHTTPFallback)
    #expect(!P2pError.pairFailed("bad mac").allowsHTTPFallback)
    #expect(!P2pError.connectFailed("timeout").allowsHTTPFallback)

    let used = OpenCodeClient.p2pPairingError(.codeUnavailable(.used))
    #expect(used.statusCode == 401)
    #expect(used.message == "That code was already used. Create a new one in Settings › Link.")

    let closed = OpenCodeClient.p2pPairingError(.codeUnavailable(.closed))
    #expect(closed.statusCode == 401)
    #expect(closed.message == "That code was cancelled or expired. Create a new one in Settings › Link.")

    let missing = OpenCodeClient.p2pPairingError(.notFound)
    #expect(missing.statusCode == 401)
  }

  @Test("Re-pairing over HTTP clears old P2P identity")
  func repairingOverHTTPClearsOldP2PIdentity() {
    let upgraded = OpenCodeServer(
      url: "http://192.168.1.20:4096",
      username: "opencode",
      password: "old_secret",
      name: "Home Box",
      p2pPeerID: samplePub,
      p2pRelays: ["wss://old.example/ws"],
      p2pDeviceID: "dev_revoked"
    )
    let repaired = OpenCodeServer(
      url: "http://192.168.1.20:4096",
      username: "opencode",
      password: "ocdev_new_token"
    ).keepingLocalSettings(of: [upgraded])
    #expect(repaired.persistenceID == upgraded.persistenceID)
    #expect(repaired.name == "Home Box")
    #expect(repaired.password == "ocdev_new_token")
    #expect(repaired.p2pPeerID == nil)
    #expect(repaired.p2pRelays.isEmpty)
    #expect(repaired.p2pDeviceID == nil)
  }

  @Test("ServerInfoPayload reads experimental.devices and ignores legacy fields")
  func serverInfoExperimentalDevicesDecoding() throws {
    let modernJSON = Data(#"""
      {"version":"2.0.0","pid":1,"experimental":{"devices":{"management":true,"p2pPairing":true,"relays":[" wss://p2p.anoma.ly/ws ",""]}}}
      """#.utf8)
    let modern = try JSONDecoder().decode(OpenCodeClient.ServerInfoPayload.self, from: modernJSON)
    #expect(modern.experimental?.devices?.management == true)
    #expect(modern.experimental?.devices?.p2pPairing == true)
    #expect(modern.advertisedP2PRelays == ["wss://p2p.anoma.ly/ws"])

    let legacyJSON = Data(#"""
      {"version":"2.0.0","pid":1,"relays":["wss://old.example/ws"],"capabilities":{"devices":{"p2pPairing":true,"relays":["wss://old.example/ws"]}}}
      """#.utf8)
    let legacy = try JSONDecoder().decode(OpenCodeClient.ServerInfoPayload.self, from: legacyJSON)
    #expect(legacy.experimental?.devices == nil)
    #expect(legacy.advertisedP2PRelays.isEmpty)

    let selfKeyJSON = Data(#"""
      {"data":{"id":"dev_99","serverPub":"\#(samplePub)","serverPeerId":"\#(samplePeerID)","relays":["wss://p2p.anoma.ly/ws"]}}
      """#.utf8)
    let selfKey = try JSONDecoder().decode(OpenCodeClient.DataPayload<OpenCodeClient.DeviceSelfKeyPayload>.self, from: selfKeyJSON)
    #expect(selfKey.data == .init(id: "dev_99", serverPub: samplePub, serverPeerId: samplePeerID, relays: ["wss://p2p.anoma.ly/ws"]))
  }

  @Test("Auto-upgrade registers self key, preserves persistenceID, and adopts p2p:// URL")
  func autoUpgradeSuccess() async {
    let server = OpenCodeServer(url: "https://box.example.com", username: "opencode", password: "secret", name: "Box")
    let adopted = LockIsolated<OpenCodeServer?>(nil)
    let sentKey = LockIsolated<String?>(nil)
    let sentPlatform = LockIsolated<String?>(nil)
    let pub = samplePub
    let peerID = samplePeerID
    let clientPub = String(repeating: "cd", count: 32)

    var initial = AppFeature.State()
    initial.$savedServer.withLock { $0 = server }
    initial.$savedServers.withLock { $0 = [server] }
    initial.connection = .loadingHome(server)
    initial.connectionGeneration = 1
    initial.connectionAttempt = .init(id: 1, server: server)

    let store = TestStore(initialState: initial) {
      AppFeature()
    } withDependencies: {
      $0.p2pClient.isAvailable = { true }
      $0.p2pClient.shouldAttemptUpgrade = { _ in true }
      $0.p2pClient.publicKeyHex = { clientPub }
      $0.openCodeClient.serverInfo = { _, _ in
        .init(
          version: "2.0.0",
          pid: 1,
          urls: nil,
          experimental: .init(devices: .init(management: true, p2pPairing: true, relays: ["wss://p2p.anoma.ly/ws"]))
        )
      }
      $0.openCodeClient.registerDeviceKey = { _, key, _, platform in
        sentKey.setValue(key)
        sentPlatform.setValue(platform)
        return .init(id: "dev_99", serverPub: pub, serverPeerId: peerID, relays: [])
      }
      $0.serverLink.adopt = { adopted.setValue($0) }
    }
    store.exhaustivity = .off

    await store.send(.homeResponse(attemptID: 1, .success(.init(projects: [], sessions: [], activeSessionIDs: []))))
    await store.receive(\.p2pUpgradeSucceeded)
    await store.finish()

    #expect(sentKey.value == clientPub)
    #expect(sentPlatform.value == "ios")
    #expect(store.state.savedServer?.p2pPeerID == peerID)
    #expect(store.state.savedServer?.p2pRelays == ["wss://p2p.anoma.ly/ws"])
    #expect(store.state.savedServer?.p2pDeviceID == "dev_99")
    #expect(store.state.savedServer?.url == server.url)
    #expect(store.state.savedServer?.password == "secret")
    #expect(store.state.savedServer?.persistenceID == server.persistenceID)
    #expect(store.state.home?.server.p2pPeerID == peerID)
    #expect(adopted.value?.url == "p2p://\(peerID)")
    #expect(adopted.value?.persistenceID == server.persistenceID)
  }

  @Test("Auto-upgrade rejects invalid self-key responses, HTTP errors, and directHTTP")
  func autoUpgradeRejectsAndSkips() async {
    let server = OpenCodeServer(url: "https://box.example.com", username: "opencode", password: "secret")
    let clientPub = String(repeating: "cd", count: 32)
    let failures = LockIsolated<Int>(0)

    var initial = AppFeature.State()
    initial.$savedServer.withLock { $0 = server }
    initial.$savedServers.withLock { $0 = [server] }
    initial.connection = .loadingHome(server)
    initial.connectionGeneration = 1
    initial.connectionAttempt = .init(id: 1, server: server)

    // Invalid serverPeerId is rejected and records backoff failure.
    let pub = samplePub
    let store = TestStore(initialState: initial) {
      AppFeature()
    } withDependencies: {
      $0.p2pClient.isAvailable = { true }
      $0.p2pClient.shouldAttemptUpgrade = { _ in true }
      $0.p2pClient.publicKeyHex = { clientPub }
      $0.p2pClient.recordUpgradeFailure = { _ in failures.withValue { $0 += 1 } }
      $0.openCodeClient.serverInfo = { _, _ in
        .init(version: "2.0.0", pid: 1, urls: nil, experimental: .init(devices: .init(p2pPairing: true, relays: ["wss://p2p.anoma.ly/ws"])))
      }
      $0.openCodeClient.registerDeviceKey = { _, _, _, _ in .init(id: "dev_1", serverPub: pub, serverPeerId: "not-hex", relays: ["wss://p2p.anoma.ly/ws"]) }
    }
    store.exhaustivity = .off
    await store.send(.homeResponse(attemptID: 1, .success(.init(projects: [], sessions: [], activeSessionIDs: []))))
    await store.finish()
    #expect(failures.value == 1)
    #expect(store.state.savedServer?.p2pPeerID == nil)

    // Server error (e.g. 404/409) records backoff failure without persisting.
    let failures2 = LockIsolated<Int>(0)
    let store2 = TestStore(initialState: initial) {
      AppFeature()
    } withDependencies: {
      $0.p2pClient.isAvailable = { true }
      $0.p2pClient.shouldAttemptUpgrade = { _ in true }
      $0.p2pClient.publicKeyHex = { clientPub }
      $0.p2pClient.recordUpgradeFailure = { _ in failures2.withValue { $0 += 1 } }
      $0.openCodeClient.serverInfo = { _, _ in
        .init(version: "2.0.0", pid: 1, urls: nil, experimental: .init(devices: .init(p2pPairing: true, relays: ["wss://p2p.anoma.ly/ws"])))
      }
      $0.openCodeClient.registerDeviceKey = { _, _, _, _ throws(OpenCodeClientError) in
        throw OpenCodeClientError(message: "Conflict", statusCode: 409)
      }
    }
    store2.exhaustivity = .off
    await store2.send(.homeResponse(attemptID: 1, .success(.init(projects: [], sessions: [], activeSessionIDs: []))))
    await store2.finish()
    #expect(failures2.value == 1)
    #expect(store2.state.savedServer?.p2pPeerID == nil)

    // Direct HTTP server never attempts upgrade.
    var direct = server
    direct.directHTTP = true
    let checked = LockIsolated(false)
    var directState = AppFeature.State()
    directState.$savedServer.withLock { $0 = direct }
    directState.$savedServers.withLock { $0 = [direct] }
    directState.connection = .loadingHome(direct)
    directState.connectionGeneration = 1
    directState.connectionAttempt = .init(id: 1, server: direct)
    let store3 = TestStore(initialState: directState) {
      AppFeature()
    } withDependencies: {
      $0.p2pClient.isAvailable = { true }
      $0.p2pClient.shouldAttemptUpgrade = { _ in
        checked.setValue(true)
        return true
      }
    }
    store3.exhaustivity = .off
    await store3.send(.homeResponse(attemptID: 1, .success(.init(projects: [], sessions: [], activeSessionIDs: []))))
    await store3.finish()
    #expect(!checked.value)
  }

  @Test("ServerLink does not fall back to HTTP when P2P rejects auth, only on connectivity errors")
  func serverLinkNoHTTPFallbackOnP2PAuthRejection() async throws {
    let httpURL = "http://192.168.1.20:4096"
    let p2pURL = "p2p://\(samplePub)"
    let server = OpenCodeServer(
      url: httpURL,
      username: "opencode",
      password: "secret",
      p2pPeerID: samplePub,
      p2pRelays: ["wss://p2p.anoma.ly/ws"]
    )

    var urlAuthError = OpenCodeClientError(message: OpenCodeClientError.rejectedCredentialsMessage)
    urlAuthError.urlErrorCode = URLError.userAuthenticationRequired.rawValue
    let authErrors = [
      OpenCodeClientError(message: OpenCodeClientError.rejectedCredentialsMessage, statusCode: 401),
      urlAuthError,
    ]

    for authError in authErrors {
      let probed = LockIsolated<[String]>([])
      let store = ServerLinkStore(health: { candidate throws(OpenCodeClientError) in
        probed.withValue { $0.append(candidate.url) }
        if candidate.isP2PURL { throw authError }
      })

      await #expect(throws: OpenCodeClientError.self) {
        _ = try await store.probe(server)
      }
      #expect(probed.value == [p2pURL])

      let routed = await store.route(server)
      #expect(routed.url == p2pURL)
      #expect(!probed.value.contains(httpURL))
    }

    // Network/timeout errors still fall back to HTTP.
    let probed = LockIsolated<[String]>([])
    let store = ServerLinkStore(health: { candidate throws(OpenCodeClientError) in
      probed.withValue { $0.append(candidate.url) }
      if candidate.isP2PURL { throw OpenCodeClientError.unreachable(.timedOut) }
    })
    let winner = try await store.probe(server)
    #expect(winner.url == httpURL)
    #expect(probed.value == [p2pURL, httpURL])
  }
}
