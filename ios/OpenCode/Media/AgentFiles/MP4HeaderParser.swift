import CoreGraphics
import CoreMedia
import Foundation
import VideoToolbox

/// Reads a video's shape, length and codec from the first bytes of an MP4,
/// MOV, M4V or 3GP file (ISO base media: nested boxes, each a size and a
/// four-character type) without AVFoundation. One small read answers for most
/// files, and a recording still being written is told apart from a finished one.
///
/// Every size in the file is untrusted: each is checked against its parent's
/// end, and nothing here loops or recurses on a number the file chose.
nonisolated enum MP4HeaderParser {
  struct VideoHeader: Equatable, Sendable {
    /// As shown, with the track's rotation applied.
    var size: CGSize
    /// Seconds; nil for a fragmented file, which doesn't say.
    var duration: Double?
    var codecFourCC: String?
    /// Nil when only AVFoundation can tell (`AVURLAsset.isPlayable`).
    var isPlayable: Bool?
  }

  /// Bytes read from `offset` in the file.
  struct RangeChunk: Equatable, Sendable {
    var offset: UInt64
    var data: Data
  }

  enum Result: Equatable, Sendable {
    case parsed(VideoHeader)
    /// The header goes on at `offset`: read there and parse again.
    case needRange(offset: UInt64, length: Int)
    /// Cut short, or still being written: there's no index of its samples.
    case incomplete
    case notISOBMFF
    /// A real file whose header doesn't answer (its index is out of reach, or
    /// it has no picture track): ask AVFoundation, and never hide it.
    case needsAVFoundation
  }

  static let headerReadBytes = 64 * 1024
  static let maxRequests = 4
  static let maxProbeBytes = 512 * 1024
  private static let maxTopLevelBoxes = 256

  /// Parses, reading more where the header says to, within
  /// `maxRequests` (the first read included) and `maxProbeBytes`. Never answers
  /// `needRange`. `fetchRange` returns nil when that part can't be read (no
  /// range support); what it throws is passed on.
  static func probe(
    initial: Data? = nil,
    totalSize: UInt64?,
    fetchRange: @Sendable (_ offset: UInt64, _ length: Int) async throws -> Data?
  ) async throws -> Result {
    var chunks = initial.map { [RangeChunk(offset: 0, data: $0)] } ?? []
    var requests = chunks.count
    var bytes = initial?.count ?? 0
    var total = totalSize
    while true {
      let result = parse(chunks: chunks, totalSize: total)
      guard case let .needRange(offset, length) = result else { return result }
      let wanted = min(length, maxProbeBytes - bytes)
      guard requests < maxRequests, wanted > 0 else { return .needsAVFoundation }
      try Task.checkCancellation()
      guard let data = try await fetchRange(offset, wanted) else { return .needsAVFoundation }
      requests += 1
      bytes += data.count
      // The file ends here, or lost its end since the first read.
      guard !data.isEmpty else { return .incomplete }
      if data.count < wanted, total == nil { total = offset + UInt64(data.count) }
      chunks.append(RangeChunk(offset: offset, data: data))
    }
  }

  static func parse(chunks: [RangeChunk], totalSize: UInt64?) -> Result {
    do {
      return try walk(Reader(chunks), total: totalSize)
    } catch let stop as Stop {
      return stop.result
    } catch {
      return .needsAVFoundation
    }
  }

  // MARK: Top level

  private struct Stop: Error {
    var result: Result
    static let incomplete = Stop(result: .incomplete)
  }

  /// What a file of this kind may start with.
  private static let leadingTypes: Set<String> = [
    "ftyp", "moov", "mdat", "wide", "free", "skip", "pnot", "pdin", "styp", "sidx", "moof", "uuid", "meta",
  ]

  private static func walk(_ reader: Reader, total: UInt64?) throws -> Result {
    var offset: UInt64 = 0
    for index in 0..<maxTopLevelBoxes {
      if let total, offset >= total || total - offset < 8 { return index == 0 ? .notISOBMFF : .incomplete }
      let box: Box
      do {
        box = try reader.box(at: offset, limit: total)
      } catch let stop as Stop where stop.result == .incomplete && index == 0 {
        return .notISOBMFF
      }
      if index == 0, !leadingTypes.contains(box.type) { return .notISOBMFF }
      if let total, let end = box.end, end > total { return .incomplete }
      if box.type == "moov" {
        // Running to the end of a file whose length isn't known: it's all there is.
        return try movie(reader, box.body..<(box.end ?? .max))
      }
      // Media data running to the end of the file has no index after it.
      guard let end = box.end else { return .incomplete }
      offset = end
    }
    return .needsAVFoundation
  }

  // MARK: Boxes

  private struct Box {
    var type: String
    var body: UInt64
    /// Nil when it runs to the end of a file whose length isn't known.
    var end: UInt64?
  }

  /// The bytes read so far, joined where they touch.
  private struct Reader {
    private var segments: [(offset: UInt64, bytes: [UInt8])] = []

    init(_ chunks: [RangeChunk]) {
      for chunk in chunks.sorted(by: { $0.offset < $1.offset }) where !chunk.data.isEmpty {
        guard let last = segments.last else {
          segments.append((chunk.offset, [UInt8](chunk.data)))
          continue
        }
        let end = last.offset + UInt64(last.bytes.count)
        if chunk.offset > end {
          segments.append((chunk.offset, [UInt8](chunk.data)))
        } else if end - chunk.offset < UInt64(chunk.data.count) {
          segments[segments.count - 1].bytes += chunk.data.dropFirst(Int(end - chunk.offset))
        }
      }
    }

    /// `count` bytes at `offset`, or a stop that asks for them.
    func bytes(at offset: UInt64, count: Int) throws -> ArraySlice<UInt8> {
      for segment in segments where offset >= segment.offset {
        let start = offset - segment.offset
        guard start < UInt64(segment.bytes.count), segment.bytes.count - Int(start) >= count else { continue }
        return segment.bytes[Int(start)..<(Int(start) + count)]
      }
      throw Stop(result: .needRange(offset: offset, length: headerReadBytes))
    }

    func integer(at offset: UInt64, count: Int) throws -> UInt64 {
      try bytes(at: offset, count: count).reduce(0) { $0 << 8 | UInt64($1) }
    }

    func fourCC(at offset: UInt64) throws -> String? {
      let bytes = try bytes(at: offset, count: 4)
      // Printable ASCII, or QuickTime's © (0xA9).
      guard bytes.allSatisfy({ (0x20...0x7E).contains($0) || $0 == 0xA9 }) else { return nil }
      return String(decoding: bytes.map { $0 == 0xA9 ? 0x63 : $0 }, as: UTF8.self)
    }

    /// The box at `offset`. `limit` is where its parent, or the file, ends.
    func box(at offset: UInt64, limit: UInt64?) throws -> Box {
      let size = try integer(at: offset, count: 4)
      guard let type = try fourCC(at: offset + 4) else { throw Stop.incomplete }
      switch size {
      case 0:
        return Box(type: type, body: offset + 8, end: limit)
      case 1:
        let large = try integer(at: offset + 8, count: 8)
        let (end, overflow) = offset.addingReportingOverflow(large)
        guard large >= 16, !overflow else { throw Stop.incomplete }
        return Box(type: type, body: offset + 16, end: end)
      default:
        let (end, overflow) = offset.addingReportingOverflow(size)
        guard size >= 8, !overflow else { throw Stop.incomplete }
        return Box(type: type, body: offset + 8, end: end)
      }
    }

    /// Calls `visit` with each box inside `range` until it returns false.
    func eachBox(in range: Range<UInt64>, _ visit: (_ type: String, _ body: Range<UInt64>) throws -> Bool) throws {
      var offset = range.lowerBound
      // Each box is at least 8 bytes, so this ends; the count only bounds a hostile one.
      for _ in 0..<4_096 {
        guard offset < range.upperBound, range.upperBound - offset >= 8 else { return }
        // A size of 0 ends a QuickTime list.
        if try integer(at: offset, count: 4) == 0 { return }
        let box = try box(at: offset, limit: range.upperBound)
        guard let end = box.end, end <= range.upperBound, box.body <= end else { throw Stop.incomplete }
        guard try visit(box.type, box.body..<end) else { return }
        offset = end
      }
      throw Stop(result: .needsAVFoundation)
    }
  }

  // MARK: moov

  private struct Track {
    var isVideo = false
    var isEnabled = true
    var size: CGSize = .zero
    var matrix: (a: Double, b: Double, c: Double, d: Double) = (1, 0, 0, 1)
    var duration: Double?
    var codec: String?
    /// The coded size, for a track header that leaves its own at zero.
    var codedSize: CGSize = .zero

    /// The rectangle the picture covers once turned: a quarter turn swaps its sides.
    var shownSize: CGSize {
      let source = size.width > 0 && size.height > 0 ? size : codedSize
      let width = Double(source.width), height = Double(source.height)
      let turned = CGSize(
        width: (abs(matrix.a * width) + abs(matrix.c * height)).rounded(),
        height: (abs(matrix.b * width) + abs(matrix.d * height)).rounded()
      )
      return turned.width > 0 && turned.height > 0 ? turned : source
    }
  }

  /// Everything needed sits ahead of the long sample tables in each track, so
  /// a two-hour movie's index is hopped through, never read whole.
  private static func movie(_ reader: Reader, _ range: Range<UInt64>) throws -> Result {
    var duration: Double?
    var video: Track?
    var hasTracks = false
    var isFragmented = false
    var isCompressed = false
    try reader.eachBox(in: range) { type, body in
      switch type {
      case "mvhd":
        duration = try seconds(reader, body)
      case "trak":
        hasTracks = true
        // The first picture track that's switched on; one that's off (a
        // still for the cover) only when there's no other.
        if video?.isEnabled != true {
          let track = try track(reader, body)
          if track.isVideo, video == nil || track.isEnabled { video = track }
        }
      case "mvex":
        isFragmented = true
      case "cmov":
        isCompressed = true
      default:
        break
      }
      // With no length in `mvhd`, whether the file is fragmented still matters.
      return !(video?.isEnabled == true && duration != nil)
    }
    guard !isCompressed else { return .needsAVFoundation }
    guard let video else { return hasTracks ? .needsAVFoundation : .incomplete }
    let size = video.shownSize
    guard size.width > 0, size.height > 0 else { return .needsAVFoundation }
    return .parsed(VideoHeader(
      size: size,
      duration: duration ?? (isFragmented ? nil : video.duration),
      codecFourCC: video.codec,
      isPlayable: video.codec.flatMap(isPlayable(codec:))
    ))
  }

  private static func track(_ reader: Reader, _ range: Range<UInt64>) throws -> Track {
    var track = Track()
    try reader.eachBox(in: range) { type, body in
      switch type {
      case "tkhd":
        try trackHeader(reader, body, &track)
        return true
      case "mdia":
        try media(reader, body, &track)
        return false
      default:
        return true
      }
    }
    return track
  }

  private static func trackHeader(_ reader: Reader, _ body: Range<UInt64>, _ track: inout Track) throws {
    // Version 1 has 64-bit dates and duration.
    let isLong = try field(reader, body, at: 0, count: 1) == 1
    track.isEnabled = try field(reader, body, at: 1, count: 3) & 1 == 1
    let matrix: UInt64 = isLong ? 52 : 40
    func fixed(_ index: UInt64) throws -> Double {
      Double(Int32(bitPattern: UInt32(try field(reader, body, at: matrix + index * 4, count: 4)))) / 65_536
    }
    // Row by row: a b u, c d v, x y w.
    track.matrix = (try fixed(0), try fixed(1), try fixed(3), try fixed(4))
    let width = Double(try field(reader, body, at: matrix + 36, count: 4)) / 65_536
    let height = Double(try field(reader, body, at: matrix + 40, count: 4)) / 65_536
    track.size = CGSize(width: width, height: height)
  }

  private static func media(_ reader: Reader, _ range: Range<UInt64>, _ track: inout Track) throws {
    try reader.eachBox(in: range) { type, body in
      switch type {
      case "mdhd":
        track.duration = try seconds(reader, body)
        return true
      case "hdlr":
        track.isVideo = try string(reader, body, at: 8) == "vide"
        return track.isVideo
      case "minf":
        try reader.eachBox(in: body) { type, body in
          guard type == "stbl" else { return true }
          try reader.eachBox(in: body) { type, body in
            guard type == "stsd" else { return true }
            try sampleDescription(reader, body, &track)
            return false
          }
          return false
        }
        return false
      default:
        return true
      }
    }
  }

  /// The first entry's codec, and its coded width and height.
  private static func sampleDescription(_ reader: Reader, _ body: Range<UInt64>, _ track: inout Track) throws {
    guard try field(reader, body, at: 4, count: 4) > 0 else { return }
    track.codec = try string(reader, body, at: 12)
    guard body.upperBound - body.lowerBound >= 44 else { return }
    track.codedSize = CGSize(
      width: Double(try field(reader, body, at: 40, count: 2)),
      height: Double(try field(reader, body, at: 42, count: 2))
    )
  }

  /// `mvhd` and `mdhd` start alike. Nil when the duration is zero or marked unknown.
  private static func seconds(_ reader: Reader, _ body: Range<UInt64>) throws -> Double? {
    let isLong = try field(reader, body, at: 0, count: 1) == 1
    let timescale = try field(reader, body, at: isLong ? 20 : 12, count: 4)
    let duration = try field(reader, body, at: isLong ? 24 : 16, count: isLong ? 8 : 4)
    let unknown: UInt64 = isLong ? .max : UInt64(UInt32.max)
    guard timescale > 0, duration > 0, duration != unknown else { return nil }
    return Double(duration) / Double(timescale)
  }

  private static func field(_ reader: Reader, _ body: Range<UInt64>, at offset: UInt64, count: Int) throws -> UInt64 {
    guard body.upperBound - body.lowerBound >= offset + UInt64(count) else { throw Stop.incomplete }
    return try reader.integer(at: body.lowerBound + offset, count: count)
  }

  private static func string(_ reader: Reader, _ body: Range<UInt64>, at offset: UInt64) throws -> String? {
    guard body.upperBound - body.lowerBound >= offset + 4 else { throw Stop.incomplete }
    return try reader.fourCC(at: body.lowerBound + offset)
  }

  // MARK: Codecs

  private static let playableCodecs: Set<String> = [
    "avc1", "avc3", "hvc1", "ap4h", "ap4x", "mp4v", "apcn", "apcs", "apco", "apch",
  ]

  static func isPlayable(codec: String) -> Bool? {
    if playableCodecs.contains(codec) { return true }
    // No phone decodes AV1 in software here, but AVFoundation has the last word.
    if codec == "av01", VTIsHardwareDecodeSupported(kCMVideoCodecType_AV1) { return true }
    return nil
  }
}
