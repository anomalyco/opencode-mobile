import ComposableArchitecture
import Foundation
import UIKit

/// Silent background upgrade of an existing authenticated HTTP(S) server to
/// OpenCode Link (`blood-p2p`). Never shows an error or blocks the user.
extension AppFeature {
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

    return .run { send in
      var settled = false
      defer {
        if !settled { p2pClient.recordUpgradeCancelled(persistenceID) }
      }
      func fail() {
        if !Task.isCancelled {
          settled = true
          p2pClient.recordUpgradeFailure(persistenceID)
        }
      }

      let info: OpenCodeClient.ServerInfoPayload
      do {
        info = try await openCodeClient.serverInfo(server, 10)
      } catch {
        fail()
        return
      }
      guard !Task.isCancelled else { return }
      let infoRelays = info.advertisedP2PRelays
      guard info.experimental?.devices?.p2pPairing == true, !infoRelays.isEmpty else {
        fail()
        return
      }

      let publicKeyHex: String
      do {
        guard let normalized = OpenCodeServer.normalizeHex64(try await p2pClient.publicKeyHex()) else {
          fail()
          return
        }
        publicKeyHex = normalized
      } catch {
        if !(error is CancellationError) { fail() }
        return
      }
      guard !Task.isCancelled else { return }

      let deviceName = await MainActor.run {
        let raw = UIDevice.current.name.trimmingCharacters(in: .whitespacesAndNewlines)
        return raw.isEmpty ? ThisDevice.name : raw
      }
      guard !Task.isCancelled else { return }

      let registered: OpenCodeClient.DeviceSelfKeyPayload
      do {
        registered = try await openCodeClient.registerDeviceKey(server, publicKeyHex, deviceName, "ios")
      } catch {
        fail()
        return
      }
      guard !Task.isCancelled else { return }

      let deviceID = registered.id.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !deviceID.isEmpty,
            let serverPub = OpenCodeServer.normalizeHex64(registered.serverPeerId)
      else {
        fail()
        return
      }
      let registeredRelays = registered.relays
        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        .filter { !$0.isEmpty }
      let relays = registeredRelays.isEmpty ? infoRelays : registeredRelays

      let probe = OpenCodeServer(
        url: "p2p://\(serverPub)",
        username: server.username,
        password: "",
        p2pServerPub: serverPub,
        p2pRelays: relays,
        p2pDeviceID: deviceID
      )
      p2pClient.register(probe)
      do {
        _ = try await openCodeClient.serverInfo(probe, ServerLinkStore.p2pOnlyProbeTimeout)
      } catch {
        fail()
        return
      }
      guard !Task.isCancelled else { return }

      settled = true
      p2pClient.recordUpgradeSuccess(persistenceID)
      await send(.p2pUpgradeSucceeded(
        persistenceID: persistenceID,
        serverPub: serverPub,
        relays: relays,
        deviceID: deviceID
      ))
    }
    .cancellable(id: CancelID.p2pUpgrade(persistenceID), cancelInFlight: true)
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
