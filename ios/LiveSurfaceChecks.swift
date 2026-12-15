// Run on the Mac against the same pairing file as the iPhone. No simulator or GUI required.
import Foundation
import ImageIO

@main
struct LiveSurfaceChecks {
  static func main() async throws {
    let file = URL(filePath: CommandLine.arguments[1])
    let pair = try JSONDecoder().decode(Pairing.self, from: Data(contentsOf: file))
    let bad = Pairing(origin: pair.origin, fingerprint: "wrong", password: "invalid")
    let (untrusted, endpoint) = try bad.connect()
    defer { untrusted.invalidateAndCancel() }
    do {
      _ = try await untrusted.data(for: bad.request(endpoint, id: nil))
      fatalError("Accepted an unpinned certificate")
    } catch { print("Rejected incorrect pin") }

    let (session, url) = try pair.connect()
    defer { session.invalidateAndCancel() }
    var denied = pair.request(url, id: nil)
    denied.setValue(nil, forHTTPHeaderField: "Authorization")
    let (_, anonymous) = try await session.data(for: denied)
    precondition((anonymous as? HTTPURLResponse)?.statusCode == 403)
    var foreign = pair.request(url, id: nil)
    foreign.setValue("https://example.org", forHTTPHeaderField: "Origin")
    let (_, crossSite) = try await session.data(for: foreign)
    precondition((crossSite as? HTTPURLResponse)?.statusCode == 403)
    let (list, _) = try await session.data(for: pair.request(url, id: nil))
    let offers = try JSONDecoder().decode([Offer].self, from: list)
    precondition(offers.contains { $0.id == "tab" })
    for offer in offers where ["tab", "canvas"].contains(offer.id) {
      let request = pair.request(url, id: offer.id)
      let (data, _) = try await session.data(for: request)
      let ws = try pair.stream(session, request: request, data: data)
      ws.resume()
      defer { ws.cancel(with: .normalClosure, reason: nil) }
      var frames = 0
      stream: while true {
        switch try await ws.receive() {
        case .data(let bytes):
          guard bytes.count > 8,
            let source = CGImageSourceCreateWithData(bytes.dropFirst(8) as CFData, nil),
            CGImageSourceCreateImageAtIndex(source, 0, nil) != nil
          else { throw URLError(.cannotDecodeContentData) }
          let frame = bytes.prefix(4).reduce(0) { $0 * 256 + Int($1) }
          try await ws.send(.string(#"{"type":"presented","frame":\#(frame)}"#))
          frames += 1
          if frames == 1 { try await ws.send(.string(#"{"type":"take"}"#)) }
        case .string(let text):
          precondition(
            (ws.response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Sec-WebSocket-Protocol")
              == "surface.v1")
          let msg = try JSONDecoder().decode(Event.self, from: Data(text.utf8))
          if msg.type == "granted", let lease = msg.lease {
            try await ws.send(
              .string(
                #"{"type":"input","lease":"\#(lease)","seq":1,"generation":1,"event":{"kind":"pointer","action":"click","x":0.25,"y":0.3}}"#
              ))
            try await ws.send(.string(#"{"type":"release","lease":"\#(lease)"}"#))
          }
          if msg.type == "watch" {
            print(offer.id, "watch → control → hand back")
            break stream
          }
          continue
        @unknown default: throw URLError(.cannotParseResponse)
        }
      }
    }
  }
  struct Event: Decodable {
    let type: String
    let lease: String?
  }
}
