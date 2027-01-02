import CryptoKit
import Darwin
import Foundation
import Security

/// Ed25519 peer identity derived from a 32-byte seed.
public final class P2pIdentity: @unchecked Sendable {
    private var seedBytes: [UInt8]
    private let privateKey: Curve25519.Signing.PrivateKey
    public let publicKey: [UInt8]
    public let idHex: String

    public init(seed: [UInt8]) throws {
        guard seed.count == 32 else {
            throw P2pError.invalidArgument("invalid Ed25519 seed length")
        }
        let key: Curve25519.Signing.PrivateKey
        do {
            key = try Curve25519.Signing.PrivateKey(rawRepresentation: seed)
        } catch {
            throw P2pError.invalidArgument("invalid Ed25519 seed")
        }
        let pub = Array(key.publicKey.rawRepresentation)
        guard pub.count == 32 else {
            throw P2pError.invalidArgument("unexpected Ed25519 public key length")
        }
        self.seedBytes = seed
        self.privateKey = key
        self.publicKey = pub
        self.idHex = P2pCrypto.hexEncode(pub)
    }

    deinit {
        P2pCrypto.wipeBytes(&seedBytes)
    }

    public var seed: [UInt8] { seedBytes }

    public func sign(_ message: [UInt8]) throws -> [UInt8] {
        do {
            let sig = try privateKey.signature(for: message)
            return Array(sig)
        } catch {
            throw P2pError.pairFailed("Ed25519 signing failed")
        }
    }
}

/// Cryptographic primitives and encoding helpers matching `opencode-p2p/src/crypto.rs`.
public enum P2pCrypto {
    private static let sigAuthDomain = Array("blood-p2p.v1.sig-auth".utf8)
    private static let pairPubDomain = Array("blood-p2p.v1.pair-pub".utf8)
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

    /// Derives the 32-byte Ed25519 public key for a 32-byte seed.
    public static func ed25519PublicKey(seed: [UInt8]) throws -> [UInt8] {
        try P2pIdentity(seed: seed).publicKey
    }

    @inline(__always)
    private static func loadU64LE(_ bytes: ArraySlice<UInt8>, offset: Int) -> UInt64 {
        let base = bytes.startIndex + offset
        var v: UInt64 = 0
        for i in 0..<8 {
            v |= UInt64(bytes[base + i]) << UInt64(i * 8)
        }
        return v
    }

    /// Returns true iff compressed edwards25519 point `pt` has canonical `y < p` (`p = 2^255 - 19`)
    /// and is neither one of the 8 small-order torsion points (orders 1, 2, 4, 8) nor either
    /// non-canonical `-0` encoding (`x = 0` occurs only at `y = 1` and `y = p - 1`).
    public static func isStrictEd25519Point(_ pt: ArraySlice<UInt8>) -> Bool {
        guard pt.count == 32 else { return false }
        let y0 = loadU64LE(pt, offset: 0)
        let y1 = loadU64LE(pt, offset: 8)
        let y2 = loadU64LE(pt, offset: 16)
        let y3 = loadU64LE(pt, offset: 24) & 0x7fff_ffff_ffff_ffff
        // Reject non-canonical y >= p = 2^255 - 19 and y = p - 1 (order 2, plus -0 sign bit).
        if y3 == 0x7fff_ffff_ffff_ffff && (y1 & y2) == UInt64.max && y0 >= 0xffff_ffff_ffff_ffec {
            return false
        }
        // Reject y = 0 (both order-4 points) and y = 1 (identity, plus -0 sign bit).
        if (y1 | y2 | y3) == 0 && y0 <= 1 {
            return false
        }
        // Reject all 4 order-8 torsion points (two y-coordinates, both sign bits).
        if y0 == 0xb027_b2c2_8f95_e826
            && y1 == 0xf098_eff2_89f4_c345
            && y2 == 0x3933_c6d3_05ac_dfd5
            && y3 == 0x05fc_536d_8802_38b1
        {
            return false
        }
        if y0 == 0x4fd8_4d3d_706a_17c7
            && y1 == 0x0f67_100d_760b_3cba
            && y2 == 0xc6cc_392c_fa53_202a
            && y3 == 0x7a03_ac92_77fd_c74e
        {
            return false
        }
        return true
    }

    /// Returns true iff little-endian 32-byte scalar `sig[32..<64]` satisfies `S < L`.
    public static func isCanonicalEd25519Scalar(_ sig: [UInt8]) -> Bool {
        guard sig.count == 64 else { return false }
        let slice = sig[0..<64]
        let s0 = loadU64LE(slice, offset: 32)
        let s1 = loadU64LE(slice, offset: 40)
        let s2 = loadU64LE(slice, offset: 48)
        let s3 = loadU64LE(slice, offset: 56)
        if s3 != 0x1000_0000_0000_0000 {
            return s3 < 0x1000_0000_0000_0000
        }
        if s2 != 0 {
            return false
        }
        if s1 != 0x14de_f9de_a2f7_9cd6 {
            return s1 < 0x14de_f9de_a2f7_9cd6
        }
        return s0 < 0x5812_631a_5cf5_d3ed
    }

    /// Strict Ed25519 verification: rejects `S >= L`, `y >= p`, `-0`, and all 8 small-order torsion
    /// points on both `publicKey` (`A`) and `R` (`signature[0..<32]`) before delegating to CryptoKit.
    public static func verifyEd25519Strict(
        publicKey: [UInt8],
        message: [UInt8],
        signature: [UInt8]
    ) -> Bool {
        guard publicKey.count == 32, signature.count == 64 else { return false }
        guard isCanonicalEd25519Scalar(signature) else { return false }
        guard isStrictEd25519Point(publicKey[0..<32]),
              isStrictEd25519Point(signature[0..<32]) else {
            return false
        }
        guard let pk = try? Curve25519.Signing.PublicKey(rawRepresentation: publicKey) else {
            return false
        }
        return pk.isValidSignature(signature, for: message)
    }

    /// Builds the 53-byte relay auth challenge preimage `"blood-p2p.v1.sig-auth" || nonce[32]`.
    public static func buildAuthMessage(nonce: [UInt8]) throws -> [UInt8] {
        guard nonce.count == 32 else {
            throw P2pError.invalidArgument("auth nonce must be 32 bytes")
        }
        var out = [UInt8]()
        out.reserveCapacity(53)
        out.append(contentsOf: sigAuthDomain)
        out.append(contentsOf: nonce)
        return out
    }

    /// Builds the 63-byte `pair_publish` signing preimage:
    /// `"blood-p2p.v1.pair-pub" || 0x00 || u64_be(seq) || status_byte || host_pub[32]`.
    public static func buildPairPublishMessage(
        seq: UInt64,
        status: PairStatus,
        hostPub: [UInt8]
    ) throws -> [UInt8] {
        guard hostPub.count == 32 else {
            throw P2pError.invalidArgument("hostPub must be 32 bytes")
        }
        var out = [UInt8]()
        out.reserveCapacity(63)
        out.append(contentsOf: pairPubDomain)
        out.append(0x00)
        var be = seq.bigEndian
        withUnsafeBytes(of: &be) { out.append(contentsOf: $0) }
        out.append(status.wireByte)
        out.append(contentsOf: hostPub)
        return out
    }

    /// Generates `count` bytes of OS cryptographic randomness.
    public static func randomBytes(count: Int) throws -> [UInt8] {
        guard count >= 0 else {
            throw P2pError.invalidArgument("negative random byte count")
        }
        if count == 0 { return [] }
        var out = [UInt8](repeating: 0, count: count)
        let status = out.withUnsafeMutableBytes { raw in
            SecRandomCopyBytes(kSecRandomDefault, count, raw.baseAddress!)
        }
        guard status == errSecSuccess else {
            throw P2pError.invalidArgument("CSPRNG failure (\(status))")
        }
        return out
    }

    /// Encodes `bytes` as lowercase ASCII hex.
    public static func hexEncode(_ bytes: some Sequence<UInt8>) -> String {
        var out = [UInt8]()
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

    /// Decodes a hex string of arbitrary even length.
    public static func hexDecode(_ string: String) throws -> [UInt8] {
        let raw = Array(string.utf8)
        guard raw.count.isMultiple(of: 2) else {
            throw P2pError.invalidArgument("odd hex length \(raw.count)")
        }
        var out = [UInt8]()
        out.reserveCapacity(raw.count / 2)
        var i = 0
        while i < raw.count {
            guard let hi = hexNibble(raw[i]), let lo = hexNibble(raw[i + 1]) else {
                throw P2pError.invalidArgument("invalid hex character")
            }
            out.append((hi << 4) | lo)
            i += 2
        }
        return out
    }

    /// Decodes a fixed-length hex string into exactly `count` bytes.
    public static func hexDecodeExact(_ string: String, count: Int) throws -> [UInt8] {
        let raw = Array(string.utf8)
        guard raw.count == count * 2 else {
            throw P2pError.invalidArgument("expected \(count * 2) hex chars, got \(raw.count)")
        }
        return try hexDecode(string)
    }

    // MARK: - Symmetric & X25519 helpers

    public static func hmacSHA256(key: [UInt8], data: [UInt8]) -> [UInt8] {
        let mac = HMAC<SHA256>.authenticationCode(for: data, using: SymmetricKey(data: key))
        return Array(mac)
    }

    /// RFC 5869 §2.3 HKDF-SHA256-Expand for a single 32-byte block (`T(1) = HMAC(PRK, info || 0x01)`).
    public static func hkdfExpand32(prk: [UInt8], info: [UInt8]) -> [UInt8] {
        var buf = [UInt8]()
        buf.reserveCapacity(info.count + 1)
        buf.append(contentsOf: info)
        buf.append(0x01)
        let out = hmacSHA256(key: prk, data: buf)
        wipeBytes(&buf)
        return out
    }

    public static func hkdfExpand16(prk: [UInt8], info: [UInt8]) -> [UInt8] {
        var full = hkdfExpand32(prk: prk, info: info)
        let out = Array(full.prefix(16))
        wipeBytes(&full)
        return out
    }

    public static func sha256Parts(_ parts: [[UInt8]]) -> [UInt8] {
        var hasher = SHA256()
        for part in parts {
            hasher.update(data: part)
        }
        return Array(hasher.finalize())
    }

    public static func x25519Public(secret: [UInt8]) throws -> [UInt8] {
        guard secret.count == 32 else {
            throw P2pError.pairFailed("invalid X25519 private key length")
        }
        do {
            let sk = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: secret)
            return Array(sk.publicKey.rawRepresentation)
        } catch {
            throw P2pError.pairFailed("invalid X25519 private key")
        }
    }

    /// Computes X25519 shared secret, rejecting low-order peer keys and all-zero shared secrets.
    public static func x25519Shared(secret: [UInt8], peer: [UInt8]) throws -> [UInt8] {
        guard secret.count == 32, peer.count == 32 else {
            throw P2pError.pairFailed("invalid X25519 key length")
        }
        let sk: Curve25519.KeyAgreement.PrivateKey
        let pk: Curve25519.KeyAgreement.PublicKey
        do {
            sk = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: secret)
            pk = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: peer)
        } catch {
            throw P2pError.pairFailed("rejected low-order X25519 peer key")
        }
        let shared: SharedSecret
        do {
            shared = try sk.sharedSecretFromKeyAgreement(with: pk)
        } catch {
            throw P2pError.pairFailed("rejected low-order X25519 peer key")
        }
        var out = shared.withUnsafeBytes { Array($0) }
        guard out.count == 32 else {
            wipeBytes(&out)
            throw P2pError.pairFailed("unexpected X25519 shared secret length")
        }
        let zeros = [UInt8](repeating: 0, count: 32)
        if ctEq(out, zeros) {
            wipeBytes(&out)
            throw P2pError.pairFailed("rejected all-zero X25519 shared secret")
        }
        return out
    }

    /// AES-128-GCM seal with all-zero 12-byte nonce, returning `ciphertext || tag[16]`.
    public static func aeadSeal(key: [UInt8], aad: [UInt8], plaintext: [UInt8]) throws -> [UInt8] {
        guard key.count == 16 else {
            throw P2pError.pairFailed("invalid AES-128-GCM key")
        }
        do {
            let nonce = try AES.GCM.Nonce(data: [UInt8](repeating: 0, count: 12))
            let box = try AES.GCM.seal(
                plaintext,
                using: SymmetricKey(data: key),
                nonce: nonce,
                authenticating: aad
            )
            var out = [UInt8]()
            out.reserveCapacity(box.ciphertext.count + box.tag.count)
            out.append(contentsOf: box.ciphertext)
            out.append(contentsOf: box.tag)
            return out
        } catch {
            throw P2pError.pairFailed("AES-128-GCM seal failed")
        }
    }

    /// AES-128-GCM open with all-zero 12-byte nonce over `ciphertext || tag[16]`.
    public static func aeadOpen(key: [UInt8], aad: [UInt8], sealed: [UInt8]) throws -> [UInt8] {
        guard key.count == 16, sealed.count >= 16 else {
            throw P2pError.pairFailed("TokenResp authentication failed (bad MAC)")
        }
        let ctCount = sealed.count - 16
        let ct = sealed[0..<ctCount]
        let tag = sealed[ctCount..<sealed.count]
        do {
            let nonce = try AES.GCM.Nonce(data: [UInt8](repeating: 0, count: 12))
            let box = try AES.GCM.SealedBox(nonce: nonce, ciphertext: ct, tag: tag)
            let plain = try AES.GCM.open(box, using: SymmetricKey(data: key), authenticating: aad)
            return Array(plain)
        } catch {
            throw P2pError.pairFailed("TokenResp authentication failed (bad MAC)")
        }
    }
}
