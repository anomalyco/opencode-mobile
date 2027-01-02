import BloodP2PKit
import ComposableArchitecture
import Foundation
import UIKit

/// Silent background upgrade of an existing authenticated HTTP(S) server to
/// OpenCode Link (`blood-p2p`). Never shows an error or blocks the user.
extension AppFeature {
  private nonisolated static let p2pPublishRetryDelays: [Duration] = [
    .milliseconds(250),
    .milliseconds(500),
    .seconds(1),
    .milliseconds(1500),
  ]

  func scheduleP2PUpgrade(for server: OpenCodeServer) -> Effect<Action> {
    guard !server.directHTTP,
          !server.hasP2P,
          !server.isP2PURL,
          p2pClient.isAvailable(),
          p2pClient.shouldAttemptUpgrade(server.persistenceID)
    else { return .none }

    let persistenceID = server.persistenceID
    p2pClient.recordUpgradeInFlight(persistenceID)
    let openCodeClient = openCodeClient
    let p2pClient = p2pClient
    let clock = clock

    return .run { send in
      let info: OpenCodeClient.ServerInfoPayload
      do {
        info = try await openCodeClient.serverInfo(server, 10)
      } catch {
        p2pClient.recordUpgradeFailure(persistenceID)
        return
      }
      let relays = info.advertisedP2PRelays
      guard info.capabilities?.devices?.p2pPairing == true, !relays.isEmpty else {
        p2pClient.recordUpgradeFailure(persistenceID)
        return
      }

      let issued: OpenCodeClient.PairIssuedPayload
      do {
        issued = try await openCodeClient.issuePairing(server)
      } catch {
        p2pClient.recordUpgradeFailure(persistenceID)
        return
      }
      let pairID = issued.id?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
      guard !pairID.isEmpty, OpenCodePairingLink.isCanonicalPairToken(issued.code) else {
        if !pairID.isEmpty {
          await openCodeClient.cancelPairing(server, pairID)
        }
        p2pClient.recordUpgradeFailure(persistenceID)
        return
      }

      let deviceName = await MainActor.run {
        let raw = UIDevice.current.name.trimmingCharacters(in: .whitespacesAndNewlines)
        return raw.isEmpty ? ThisDevice.name : raw
      }

      // The server issues with `waitForPublish: false`, so retry briefly on `notFound` only.
      var enrolled: EnrolledServer?
      for attempt in 0...Self.p2pPublishRetryDelays.count {
        do {
          enrolled = try await p2pClient.pair(issued.code, relays, deviceName)
          break
        } catch P2pError.notFound where attempt < Self.p2pPublishRetryDelays.count {
          do {
            try await clock.sleep(for: Self.p2pPublishRetryDelays[attempt])
          } catch {
            await openCodeClient.cancelPairing(server, pairID)
            p2pClient.recordUpgradeFailure(persistenceID)
            return
          }
        } catch {
          await openCodeClient.cancelPairing(server, pairID)
          p2pClient.recordUpgradeFailure(persistenceID)
          return
        }
      }

      guard let enrolled else {
        await openCodeClient.cancelPairing(server, pairID)
        p2pClient.recordUpgradeFailure(persistenceID)
        return
      }

      let probe = OpenCodeServer(
        url: "p2p://\(enrolled.serverPubHex)",
        username: server.username,
        password: "",
        p2pServerPub: enrolled.serverPubHex,
        p2pRelays: enrolled.relayURLs,
        p2pDeviceID: enrolled.deviceID
      )
      p2pClient.register(probe)
      do {
        _ = try await openCodeClient.serverInfo(probe, ServerLinkStore.p2pOnlyProbeTimeout)
      } catch {
        p2pClient.recordUpgradeFailure(persistenceID)
        return
      }

      p2pClient.recordUpgradeSuccess(persistenceID)
      await send(.p2pUpgradeSucceeded(
        persistenceID: persistenceID,
        serverPub: enrolled.serverPubHex,
        relays: enrolled.relayURLs,
        deviceID: enrolled.deviceID
      ))
    }
    .cancellable(id: CancelID.p2pUpgrade, cancelInFlight: true)
  }

  func applyP2PUpgrade(
    persistenceID: String,
    serverPub: String,
    relays: [String],
    deviceID: String,
    _ state: inout State
  ) -> Effect<Action> {
    guard let normalizedPub = OpenCodeServer.normalizeHex64(serverPub) else { return .none }
    var upgraded: OpenCodeServer?

    if state.savedServers.contains(where: { $0.persistenceID == persistenceID && !$0.directHTTP }) {
      state.$savedServers.withLock { servers in
        for index in servers.indices where servers[index].persistenceID == persistenceID && !servers[index].directHTTP {
          servers[index].p2pServerPub = normalizedPub
          servers[index].p2pRelays = relays
          servers[index].p2pDeviceID = deviceID
          if upgraded == nil { upgraded = servers[index] }
        }
      }
    }

    if let current = state.savedServer, current.persistenceID == persistenceID, !current.directHTTP {
      state.$savedServer.withLock { saved in
        saved?.p2pServerPub = normalizedPub
        saved?.p2pRelays = relays
        saved?.p2pDeviceID = deviceID
        if upgraded == nil { upgraded = saved }
      }
    }

    guard let upgraded, let p2pURL = upgraded.p2pURL else { return .none }
    p2pClient.register(upgraded)

    if let homeServer = state.home?.server, homeServer.persistenceID == persistenceID, !homeServer.directHTTP {
      state.home?.server.p2pServerPub = normalizedPub
      state.home?.server.p2pRelays = relays
      state.home?.server.p2pDeviceID = deviceID
    }
    serverLink.adopt(upgraded.at(url: p2pURL))
    AppLog.network.info("p2p upgrade: enabled OpenCode Link for saved server")
    return .none
  }
}
