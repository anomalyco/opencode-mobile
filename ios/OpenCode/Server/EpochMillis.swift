import Foundation

/// An epoch-millisecond timestamp from the wire: finite and within
/// `0...maximum`. Anything else is no timestamp, so an off-schema value never
/// fails the payload around it or traps a later integer conversion.
nonisolated struct EpochMillis: Hashable, Sendable, Decodable {
  /// Desktop's ceiling (`OptTimestamp`): 48 bits, past the year 10000.
  static let maximum: Int64 = (1 << 48) - 2
  /// 1970-01-01, where a required timestamp with no valid value sorts.
  static let epoch = EpochMillis(checked: 0)

  let value: Int64

  private init(checked value: Int64) {
    self.value = value
  }

  /// Fractions of a millisecond are dropped, after the range check.
  init?(_ raw: Double) {
    guard raw >= 0, raw <= Double(Self.maximum) else { return nil }
    value = Int64(raw.rounded(.towardZero))
  }

  init(from decoder: any Decoder) throws {
    let container = try decoder.singleValueContainer()
    guard let parsed = Self(try container.decode(Double.self)) else {
      throw DecodingError.dataCorruptedError(in: container, debugDescription: "Timestamp out of range")
    }
    self = parsed
  }

  var date: Date { Date(timeIntervalSince1970: Double(value) / 1_000) }
}

nonisolated extension KeyedDecodingContainer {
  /// The timestamp at `key`; nil when it is absent or isn't a valid one.
  func epochMillis(forKey key: Key) -> EpochMillis? {
    try? decodeIfPresent(EpochMillis.self, forKey: key)
  }
}
