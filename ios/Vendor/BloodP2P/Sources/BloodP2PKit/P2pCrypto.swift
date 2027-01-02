import Darwin
import Foundation
import Security

/// Ed25519 peer identity derived from a 32-byte seed via `libblood_p2p` (`bp_ep_identity`).
public final class P2pIdentity: @unchecked Sendable {
    private var seedBytes: [UInt8]
    /// Raw 32-byte Ed25519 public key.
    public let publicKey: [UInt8]
    /// 64-char lowercase hex of the raw Ed25519 public key.
    public let publicKeyHex: String
    /// Hashed v2 `peer_id` (`SHA-256("blood-p2p.v2.peer-id\0\x01" || publicKey)`).
    public let peerID: [UInt8]
    /// 64-char lowercase hex of the hashed v2 `peer_id`.
    public let peerIDHex: String

    public init(seed: [UInt8]) throws {
        let derived = try P2pFFI.deriveIdentity(seed: seed)
        self.seedBytes = seed
        self.publicKey = derived.publicKey
        self.publicKeyHex = P2pCrypto.hexEncode(derived.publicKey)
        self.peerID = derived.peerID
        self.peerIDHex = P2pCrypto.hexEncode(derived.peerID)
    }

    deinit {
        P2pCrypto.wipeBytes(&seedBytes)
    }

    public var seed: [UInt8] { seedBytes }
}

/// Byte-level hygiene, OS entropy, and hex helpers. All P2P cryptography runs in `libblood_p2p`.
public enum P2pCrypto {
    private static let hexLUT = Array("0123456789abcdef".utf8)

    /// Best-effort volatile zeroing of secret byte buffers using `memset_s`.
    public static func wipeBytes(_ bytes: inout [UInt8]) {
        guard !bytes.isEmpty else { return }
        let count = bytes.count
        bytes.withUnsafeMutableBytes { raw in
            if let base = raw.baseAddress {
                _ = memset_s(base, count, 0, count)
            }
        }
    }

    /// Constant-time equality over equal-length byte slices.
    public static func ctEq(_ a: [UInt8], _ b: [UInt8]) -> Bool {
        guard a.count == b.count else { return false }
        var diff: UInt8 = 0
        for i in 0..<a.count {
            diff |= a[i] ^ b[i]
        }
        return diff == 0
    }

    /// Derives the 32-byte raw Ed25519 public key for a 32-byte seed via `bp_ep_identity`.
    public static func ed25519PublicKey(seed: [UInt8]) throws -> [UInt8] {
        try P2pFFI.deriveIdentity(seed: seed).publicKey
    }

    /// Generates `count` cryptographically secure random bytes from the OS.
    public static func randomBytes(count: Int) throws -> [UInt8] {
        guard count >= 0 else { throw P2pError.invalidArgument("negative random byte count") }
        if count == 0 { return [] }
        var out = [UInt8](repeating: 0, count: count)
        let status = out.withUnsafeMutableBytes { raw in
            SecRandomCopyBytes(kSecRandomDefault, count, raw.baseAddress!)
        }
        guard status == errSecSuccess else {
            throw P2pError.connectFailed("SecRandomCopyBytes failed (\(status))")
        }
        return out
    }

    /// Encodes bytes as lowercase hexadecimal.
    public static func hexEncode(_ bytes: [UInt8]) -> String {
        if bytes.isEmpty { return "" }
        var out = [UInt8]()
        out.reserveCapacity(bytes.count * 2)
        for b in bytes {
            out.append(hexLUT[Int(b >> 4)])
            out.append(hexLUT[Int(b & 0x0f)])
        }
        return String(decoding: out, as: UTF8.self)
    }

    @inline(__always)
    private static func hexNibble(_ b: UInt8) -> UInt8? {
        switch b {
        case 0x30...0x39: return b - 0x30
        case 0x61...0x66: return b - 0x61 + 10
        case 0x41...0x46: return b - 0x41 + 10
        default: return nil
        }
    }

    /// Decodes an even-length ASCII hex string (case-insensitive).
    public static func hexDecode(_ hex: String) throws -> [UInt8] {
        let bytes = Array(hex.utf8)
        guard bytes.count.isMultiple(of: 2) else {
            throw P2pError.invalidArgument("odd-length hex string")
        }
        var out = [UInt8]()
        out.reserveCapacity(bytes.count / 2)
        var i = 0
        while i < bytes.count {
            guard let hi = hexNibble(bytes[i]), let lo = hexNibble(bytes[i + 1]) else {
                throw P2pError.invalidArgument("invalid hex character")
            }
            out.append((hi << 4) | lo)
            i += 2
        }
        return out
    }

    /// Decodes an ASCII hex string of exact byte length `count`.
    public static func hexDecodeExact(_ hex: String, count: Int) throws -> [UInt8] {
        guard hex.utf8.count == count * 2 else {
            throw P2pError.invalidArgument("expected \(count * 2) hex chars")
        }
        return try hexDecode(hex)
    }
}
