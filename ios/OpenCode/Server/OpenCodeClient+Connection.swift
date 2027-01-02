import BloodP2PKit
import ComposableArchitecture
import Foundation
import UIKit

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
    let timeout: TimeInterval = if server.isP2PURL {
      server.isP2POnly ? ServerLinkStore.p2pOnlyProbeTimeout : ServerLinkStore.p2pProbeTimeout
    } else {
      ServerLinkStore.probeTimeout
    }
    let info: ServerInfoPayload = try await request(
      path: "/api/info", timeout: timeout, retry: .once,
      followsRedirects: false, isConnectionProbe: true, server: server
    )
    guard info.identifies(server) else {
      throw OpenCodeClientError(message: "A different OpenCode server answered at this address.")
    }
    await OpenCodeReadCache.shared.storeServerVersion(info.version, for: server.persistenceID)
  }

  @concurrent
  static func requestServerInfo(_ server: OpenCodeServer, timeout: TimeInterval) async throws(OpenCodeClientError) -> ServerInfoPayload {
    try await request(
      path: "/api/info", timeout: timeout, retry: .once,
      followsRedirects: false, isConnectionProbe: true, server: server,
      cachePolicy: .reloadIgnoringLocalCacheData
    )
  }

  @concurrent
  static func requestRegisterDeviceKey(
    _ server: OpenCodeServer,
    key: String,
    name: String?,
    platform: String
  ) async throws(OpenCodeClientError) -> DeviceSelfKeyPayload {
    struct Body: Encodable {
      var key: String
      var name: String?
      var platform: String
    }
    let trimmedName = name?.trimmingCharacters(in: .whitespacesAndNewlines)
    let response: DataPayload<DeviceSelfKeyPayload> = try await request(
      path: "/api/experimental/device/self/key",
      method: "PUT",
      body: encodedBody(Body(
        key: key,
        name: trimmedName?.isEmpty == false ? trimmedName : nil,
        platform: platform
      )),
      timeout: 10,
      idempotency: .idempotent,
      retry: .once,
      followsRedirects: false,
      server: server
    )
    return response.data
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

  static func p2pPairingError(_ error: P2pError) -> OpenCodeClientError {
    switch error {
    case .codeUnavailable(.used):
      return OpenCodeClientError(
        message: "That code was already used. Create a new one in Settings › Link.",
        statusCode: 401
      )
    case .codeUnavailable(.closed):
      return OpenCodeClientError(
        message: "That code was cancelled or expired. Create a new one in Settings › Link.",
        statusCode: 401
      )
    case .notFound:
      return OpenCodeClientError(
        message: "Couldn’t find that link code. It may have expired. Create a new one in Settings › Link or run opencode link.",
        statusCode: 401
      )
    case .invalidCode:
      return OpenCodeClientError(
        message: "That isn’t a valid OpenCode link code. Create a new one in Settings › Link or run opencode link."
      )
    case .relayUnavailable:
      return OpenCodeClientError(
        message: "Couldn’t reach the OpenCode Link relay. Check your connection and try again."
      )
    default:
      return OpenCodeClientError(message: "Couldn’t link with the computer: \(error.description)")
    }
  }

  @concurrent
  static func requestRedeemPairing(_ link: OpenCodePairingLink) async throws(OpenCodeClientError) -> OpenCodeServer {
    @Dependency(\.p2pClient) var p2pClient
    let candidates = link.redeemOrigins

    if !link.directHTTP, link.isPairToken, p2pClient.isAvailable() {
      let deviceName = await MainActor.run {
        let raw = UIDevice.current.name.trimmingCharacters(in: .whitespacesAndNewlines)
        return raw.isEmpty ? ThisDevice.name : raw
      }
      var enrolled: EnrolledServer?
      do {
        enrolled = try await p2pClient.pair(link.code, link.relays, deviceName)
      } catch let p2pError as P2pError {
        let canFallback = !candidates.isEmpty && !link.isLoopback && p2pError.allowsHTTPFallback
        if !canFallback {
          if link.isLoopback && p2pError.allowsHTTPFallback {
            let message = await MainActor.run { loopbackPairingMessage }
            throw OpenCodeClientError(message: message)
          }
          throw p2pPairingError(p2pError)
        }
      } catch {
        throw OpenCodeClientError(message: "Couldn’t link with the computer.")
      }

      if let enrolled {
        var server = OpenCodeServer(
          url: "p2p://\(enrolled.serverPeerIDHex)",
          username: "opencode",
          password: "",
          name: link.name,
          reportedHostname: enrolled.serverName,
          p2pServerPub: enrolled.serverPeerIDHex,
          p2pRelays: enrolled.relayURLs,
          p2pDeviceID: enrolled.deviceID
        )
        p2pClient.register(server)
        // The single-use pairing code is already spent; keep the enrolled server
        // even if this initial metadata probe fails.
        if let info = try? await requestServerInfo(server, timeout: ServerLinkStore.p2pOnlyProbeTimeout) {
          if server.reportedHostname == nil {
            server.reportedHostname = info.hostname.flatMap(OpenCodeServer.displayName(fromHostname:))
          }
          await OpenCodeReadCache.shared.storeServerVersion(info.version, for: server.persistenceID)
        }
        return server
      }
    }

    guard !candidates.isEmpty else {
      throw OpenCodeClientError(message: "Couldn’t link because OpenCode Link isn’t available.")
    }
    if link.isLoopback {
      let message = await MainActor.run { loopbackPairingMessage }
      throw OpenCodeClientError(message: message)
    }

    // Which address the phone can reach depends on its network, so every
    // listed one is tried at once. The code is single-use: at most one
    // redemption succeeds, and the others fail with 401 or a network error.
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
            // (`opencode link`) takes several seconds on a slow network.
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
      followsRedirects: false, server: server, cachePolicy: .reloadIgnoringLocalCacheData
    ) {
      if let urls = info.urls { reported = urls }
      server.reportedHostname = info.hostname.flatMap(OpenCodeServer.displayName(fromHostname:))
    }
    var seen: Set<String> = [server.url]
    server.alternateURLs = (candidates + reported)
      .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "/")) }
      .filter { !OpenCodeServer.isLoopback($0) && OpenCodeServer(url: $0, username: "", password: "").endpoint(path: "/") != nil }
      .filter { seen.insert($0).inserted }
    if link.directHTTP {
      server.directHTTP = true
    }
    return server
  }

  /// The most telling reason no address redeemed the code: a server that
  /// answered beats one that couldn't be reached.
  static func pairingFailure(_ failures: [OpenCodeClientError]) -> OpenCodeClientError {
    let details = failures.flatMap(\.connectionFailures)
    if failures.contains(where: { $0.statusCode == 401 }) {
      return OpenCodeClientError(
        message: "Couldn’t pair because this code expired or was already used. Pairing links work once and expire quickly—link previews in Messages or Slack can use them up. Open Settings › Link in OpenCode Desktop or run opencode link to generate a fresh code.",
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

  /// Exchange public keys on the saved server, never on the push relay. A plain LAN
  /// connection can't authenticate this exchange; use a paired HTTPS alternate if available.
  @concurrent
  static func pairNotificationPreview(
    server: OpenCodeServer, callbackURL: URL, ref: String, publicKey: String
  ) async throws(OpenCodeClientError) -> String {
    struct Input: Encodable { var callbackURL: URL; var ref: String; var publicKey: String }
    struct Body: Encodable { var input: Input }
    struct Reply: Decodable, Sendable {
      struct Output: Decodable, Sendable { var publicKey: String }
      var output: Output
    }
    guard let secure = server.candidateURLs.first(where: {
      OpenCodeServer.parseP2PURL($0) != nil || URLComponents(string: $0)?.scheme?.lowercased() == "https"
    }) else {
      throw OpenCodeClientError(message: "Encrypted notification previews need an HTTPS or OpenCode Link connection.")
    }
    let response: Reply = try await request(
      path: "/api/rpc/mobile-notifications/pair", method: "POST",
      body: encodedBody(Body(input: .init(callbackURL: callbackURL, ref: ref, publicKey: publicKey))),
      timeout: 3, idempotency: .idempotent, retry: .once, followsRedirects: false, server: server.at(url: secure)
    )
    return response.output.publicKey
  }

  @concurrent
  static func requestNotifyPluginStatus(_ server: OpenCodeServer) async throws(OpenCodeClientError) -> OpenCodeNotifyPluginStatus {
    /// Lenient: the list mixes builtins and packages, and only the ID and
    /// status matter here.
    struct Plugin: Decodable, Sendable {
      struct State: Decodable, Sendable { var status: String? }
      var id: String?
      var state: State?
    }
    let payload: DataPayload<[Plugin]> = try await request(path: "/api/plugin", server: server)
    guard let plugin = payload.data.first(where: { $0.id == OpenCodeNotifyPluginStatus.pluginID }) else { return .missing }
    return plugin.state?.status == "active" ? .active : .inactive
  }
}
