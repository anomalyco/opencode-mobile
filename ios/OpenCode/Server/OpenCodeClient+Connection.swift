import Foundation

nonisolated extension OpenCodeClient {
  /// Whether this address answers as this server. Probes race every address
  /// and the first verified one wins; retrying a dead address would hold
  /// that choice up, so a probe is sent once. A redirect (a captive portal),
  /// a page that isn't the V2 info, or a 401 (another server, or a password
  /// that no longer works) doesn't count. With a password, the answer itself
  /// proves the server holds it; without one, an address on someone else's
  /// network could be any OpenCode server, so its own address list must
  /// include one of ours.
  @concurrent
  static func requestHealth(_ server: OpenCodeServer) async throws(OpenCodeClientError) {
    let info: ServerInfoPayload = try await request(
      path: "/api/info", timeout: ServerLinkStore.probeTimeout, retry: .once,
      followsRedirects: false, isConnectionProbe: true, server: server
    )
    guard info.identifies(server) else {
      throw OpenCodeClientError(message: "A different OpenCode server answered at this address.")
    }
    await OpenCodeReadCache.shared.storeServerVersion(info.version, for: server.persistenceID)
  }

  private struct DefaultLocationPayload: Decodable, Sendable { var directory: String }

  /// The server's default location (`GET /api/location` with no directory).
  @concurrent
  static func requestDefaultDirectory(_ server: OpenCodeServer) async -> String? {
    let payload: DefaultLocationPayload? = try? await request(path: "/api/location", retry: .once, server: server)
    guard let directory = payload.flatMap({ $0.directory.isEmpty ? nil : $0.directory }) else { return nil }
    AgentFileLoader.rememberDefaultDirectory(directory, for: server)
    return directory
  }

  @concurrent
  static func requestRedeemPairing(_ link: OpenCodePairingLink) async throws(OpenCodeClientError) -> OpenCodeServer {
    // Which address the phone can reach depends on its network, so every
    // listed one is tried at once. The code is single-use: at most one
    // redemption succeeds, and the others fail with 401 or a network error.
    let candidates = link.redeemOrigins
    let outcome = await withTaskGroup(
      of: Result<OpenCodeServer, OpenCodeClientError>.self,
      returning: Result<OpenCodeServer, OpenCodeClientError>.self
    ) { group in
      for origin in candidates {
        group.addTask {
          // The connect route is unauthenticated; the single-use code is the credential.
          let anonymous = OpenCodeServer(url: origin, username: "opencode", password: "")
          do throws(OpenCodeClientError) {
            // The server spends the code as the request arrives, so giving up early
            // leaves only a used code. A first request through a remote tunnel
            // (`opencode pair --remote`) takes several seconds on a slow network.
            // A GET, but it spends the code: never sent twice, and never follows redirects.
            let session: PairingSessionPayload = try await request(
              path: "/auth/connect/\(link.code)", timeout: 15, idempotency: .unsafe, retry: .once,
              followsRedirects: false, isConnectionProbe: true, server: anonymous
            )
            var server = OpenCodeServer(url: origin, username: "opencode", password: session.token)
            // Whoever minted the link picked its name for this server, so it wins over the computer's own.
            server.name = link.name ?? session.deviceName
            return .success(server)
          } catch {
            return .failure(error)
          }
        }
      }
      var failures: [OpenCodeClientError] = []
      while let result = await group.next() {
        switch result {
        case let .success(server):
          group.cancelAll()
          return .success(server)
        case let .failure(error):
          failures.append(error)
        }
      }
      return .failure(pairingFailure(failures))
    }
    var server: OpenCodeServer
    switch outcome {
    case let .success(redeemed): server = redeemed
    case let .failure(error): throw error
    }
    // Other reachable addresses (LAN, tailnet) let the phone reconnect when it
    // changes networks. The server's own list is optional: an older server
    // without it still pairs.
    var reported: [String] = []
    if let info: ServerInfoPayload = try? await request(
      path: "/api/info", timeout: ServerLinkStore.probeTimeout, retry: .once,
      followsRedirects: false, server: server
    ) {
      if let urls = info.urls { reported = urls }
      server.reportedHostname = info.hostname.flatMap(OpenCodeServer.displayName(fromHostname:))
    }
    var seen: Set<String> = [server.url]
    server.alternateURLs = (candidates + reported)
      .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "/")) }
      .filter { !OpenCodeServer.isLoopback($0) && OpenCodeServer(url: $0, username: "", password: "").endpoint(path: "/") != nil }
      .filter { seen.insert($0).inserted }
    return server
  }

  /// The most telling reason no address redeemed the code: a server that
  /// answered beats one that couldn't be reached.
  static func pairingFailure(_ failures: [OpenCodeClientError]) -> OpenCodeClientError {
    let details = failures.flatMap(\.connectionFailures)
    if failures.contains(where: { $0.statusCode == 401 }) {
      return OpenCodeClientError(
        message: "Couldn’t pair because this code expired or was already used. Pairing links work once and expire quickly—link previews in Messages or Slack can use them up. Open Settings › Pairing in OpenCode Desktop or run opencode pair --remote to generate a fresh code.",
        statusCode: 401, connectionFailures: details
      )
    }
    if failures.contains(where: { $0.statusCode == 404 }) {
      return OpenCodeClientError(
        message: "Couldn’t pair because this server doesn’t support pairing links. Update OpenCode Desktop or CLI on your computer, or enter the server manually.",
        statusCode: 404, connectionFailures: details
      )
    }
    var failure = failures.last ?? OpenCodeClientError(message: "Couldn’t reach the OpenCode server")
    failure.connectionFailures = details
    return failure
  }

  @concurrent
  static func requestRegisterPushDevice(
    _ server: OpenCodeServer,
    deviceID: String,
    callbackURL: URL,
    expiresAt: Int64,
    publicKey: String,
    name: String,
    level: String
  ) async throws(OpenCodeClientError) -> String {
    struct Settings: Encodable {
      var `default`: String
    }
    struct Body: Encodable {
      var callbackURL: String
      var expiresAt: Int64
      var publicKey: String
      var platform: String
      var name: String
      var settings: Settings
    }
    struct Reply: Decodable, Sendable {
      struct Registered: Decodable, Sendable { var publicKey: String }
      var data: Registered
    }
    let body = Body(
      callbackURL: callbackURL.absoluteString,
      expiresAt: expiresAt,
      publicKey: publicKey,
      platform: "ios",
      name: name,
      settings: Settings(default: level)
    )
    let response: Reply = try await request(
      path: "/api/experimental/push/device/\(deviceID)", method: "PUT",
      body: encodedBody(body),
      timeout: 3, idempotency: .idempotent, retry: .once, followsRedirects: false, server: server
    )
    return response.data.publicKey
  }

  @concurrent
  static func requestRemovePushDevice(_ server: OpenCodeServer, deviceID: String) async throws(OpenCodeClientError) {
    _ = try await perform(
      path: "/api/experimental/push/device/\(deviceID)", method: "DELETE",
      timeout: 3, idempotency: .idempotent, retry: .once, followsRedirects: false, server: server
    )
  }

  @concurrent
  static func requestOffersPush(_ server: OpenCodeServer) async throws(OpenCodeClientError) -> Bool {
    do throws(OpenCodeClientError) {
      _ = try await perform(
        path: "/api/experimental/push",
        timeout: 3, retry: .once, followsRedirects: false, server: server
      )
      return true
    } catch {
      if error.statusCode == 404 { return false }
      throw error
    }
  }

  @concurrent
  static func requestMutedPushSessions(_ server: OpenCodeServer, deviceID: String) async throws(OpenCodeClientError) -> Set<String>? {
    struct Bell: Decodable, Sendable { var level: String }
    struct Device: Decodable, Sendable {
      var id: String
      var sessions: [String: Bell]
    }
    struct Info: Decodable, Sendable { var devices: [Device] }
    let reply: DataPayload<Info> = try await request(
      path: "/api/experimental/push",
      timeout: 3, retry: .once, followsRedirects: false, server: server
    )
    guard let device = reply.data.devices.first(where: { $0.id == deviceID }) else { return nil }
    var muted = Set<String>()
    for (sessionID, bell) in device.sessions where bell.level == "none" {
      muted.insert(sessionID)
    }
    return muted
  }

  @concurrent
  static func requestSetPushSessionMuted(
    _ server: OpenCodeServer, deviceID: String, sessionID: String, muted: Bool
  ) async throws(OpenCodeClientError) {
    struct Bell: Encodable { var level: String }
    _ = try await perform(
      path: "/api/experimental/push/device/\(deviceID)/session/\(sessionID)",
      method: muted ? "PUT" : "DELETE",
      body: muted ? try encodedBody(Bell(level: "none")) : nil,
      timeout: 3, idempotency: .idempotent, retry: .once, followsRedirects: false, server: server
    )
  }
}
