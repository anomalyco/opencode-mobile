import Foundation
import ImageIO
import SwiftUI

@main
struct LiveSurfaceApp: App {
  @Environment(\.scenePhase) private var phase
  @State private var client = SurfaceClient()

  var body: some Scene {
    WindowGroup {
      Viewer(client: client)
        .privacySensitive()
        .opacity(phase == .active ? 1 : 0)
        .onChange(of: phase, initial: true) { _, phase in
          if phase == .active { client.refresh() } else { client.disconnect() }
        }
    }
  }
}

@MainActor @Observable
final class SurfaceClient {
  var offers: [Offer] = []
  var status = "Looking for your Mac…"
  var image: UIImage?
  var connected = false
  var inputs: Set<String> = []
  var isolation = ""
  var fps = 0
  var latency = "–"
  private var pending: [Int: TimeInterval] = [:]
  private var meter: Task<Void, Never>?
  private var frames = 0
  var controlling: Bool { lease != nil }
  private var lease: String?
  private var taking = false
  private var resizing = false
  private var generation = 0
  private var sequence = 0
  private var session: URLSession?
  private var socket: URLSessionWebSocketTask?
  private var work: Task<Void, Never>?
  private var heartbeat: Task<Void, Never>?

  func refresh() { start(nil) }
  func watch(_ id: String) { start(id) }

  func disconnect() {
    meter?.cancel()
    pending.removeAll()
    fps = 0
    frames = 0
    latency = "–"
    work?.cancel()
    heartbeat?.cancel()
    socket?.cancel(with: .goingAway, reason: nil)
    session?.invalidateAndCancel()
    session = nil
    socket = nil
    lease = nil
    connected = false
    inputs = []
    image = nil
    generation = 0
    taking = false
    resizing = false
    status = "Disconnected"
  }

  private func start(_ id: String?) {
    disconnect()
    status = "Connecting…"
    work = Task {
      do {
        let file = URL.documentsDirectory.appending(path: "surface.json")
        var localFile = file
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try localFile.setResourceValues(values)
        try FileManager.default.setAttributes(
          [.protectionKey: FileProtectionType.complete], ofItemAtPath: file.path)
        let pair = try JSONDecoder().decode(Pairing.self, from: Data(contentsOf: file))
        let (session, url) = try pair.connect()
        self.session = session
        let req = pair.request(url, id: id)
        let (data, response) = try await session.data(for: req)
        try Task.checkCancellation()
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
          throw URLError(.badServerResponse)
        }
        guard id != nil else {
          offers = try JSONDecoder().decode([Offer].self, from: data)
          status = "Choose a surface"
          return
        }
        let ws = try pair.stream(session, request: req, data: data)
        socket = ws
        ws.resume()
        meter = Task {
          while !Task.isCancelled {
            do { try await Task.sleep(for: .seconds(1)) } catch { return }
            fps = frames
            frames = 0
          }
        }
        while !Task.isCancelled {
          let message = try await ws.receive()
          try Task.checkCancellation()
          switch message {
          case .data(let bytes):
            let frame = try await Self.decode(bytes)
            try Task.checkCancellation()
            image = UIImage(cgImage: frame)
            let next = Self.number(bytes, 4)
            if next != generation { resizing = false }
            generation = next
            frames += 1
            connected = true
            send(["type": "presented", "frame": Self.number(bytes, 0)])
          case .string(let text):
            guard
              let msg = try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any]
            else { throw URLError(.cannotParseResponse) }
            switch msg["type"] as? String {
            case "ready":
              let caps = msg["capabilities"] as? [String: Any] ?? [:]
              inputs = Set(
                ["pointer", "keyboard", "wheel", "resize"].filter { caps[$0] as? Bool == true })
              isolation = caps["control_isolation"] as? String ?? ""
              status = "Watching"
            case "granted":
              taking = false
              lease = msg["lease"] as? String
              status = "You have control"
              heartbeat = Task {
                while !Task.isCancelled {
                  do { try await Task.sleep(for: .seconds(3)) } catch { return }
                  guard let lease else { return }
                  send(["type": "renew", "lease": lease])
                }
              }
            case "watch":
              taking = false
              status = "Watching"
            case "applied":
              if let seq = msg["seq"] as? Int, let start = pending.removeValue(forKey: seq) {
                latency = String(Int((ProcessInfo.processInfo.systemUptime - start) * 1000))
              }
            default: break
            }
          @unknown default: throw URLError(.cannotParseResponse)
          }
        }
      } catch {
        guard !Task.isCancelled else { return }
        disconnect()
        status = "Couldn’t connect. Check pairing and Local Network access."
      }
    }
  }

  nonisolated static func number(_ data: Data, _ offset: Int) -> Int {
    Int(
      data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self).bigEndian })
  }

  @concurrent static func decode(_ bytes: Data) async throws -> CGImage {
    guard bytes.count > 8,
      let source = CGImageSourceCreateWithData(bytes.dropFirst(8) as CFData, nil),
      let p = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
      let w = p[kCGImagePropertyPixelWidth] as? Int, let h = p[kCGImagePropertyPixelHeight] as? Int,
      (1...1600).contains(w), (1...1600).contains(h),
      let frame = CGImageSourceCreateImageAtIndex(
        source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
    else { throw URLError(.cannotDecodeContentData) }
    return frame
  }

  func take() {
    guard connected, !inputs.isEmpty, !taking, lease == nil else { return }
    taking = true
    send(["type": "take"])
  }

  func release() {
    guard let lease else { return }
    taking = true
    self.lease = nil
    heartbeat?.cancel()
    send(["type": "release", "lease": lease])
  }

  func input(_ event: [String: Any]) {
    guard let lease, !resizing, let kind = event["kind"] as? String, inputs.contains(kind) else {
      return
    }
    if kind == "resize" { resizing = true }
    guard pending.count < 64 else {
      disconnect()
      return
    }
    sequence += 1
    pending[sequence] = ProcessInfo.processInfo.systemUptime
    send([
      "type": "input", "event": event, "generation": generation, "seq": sequence, "lease": lease,
    ])
  }

  private func send(_ message: [String: Any]) {
    guard let ws = socket, let data = try? JSONSerialization.data(withJSONObject: message) else {
      return
    }
    ws.send(.string(String(decoding: data, as: UTF8.self))) { [weak self, weak ws] error in
      if error != nil { Task { @MainActor in if self?.socket === ws { self?.disconnect() } } }
    }
  }
}
