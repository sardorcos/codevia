import CryptoKit
import Foundation

/// OpenSSH-style fingerprints: "SHA256:" + base64 (without "=" padding) of the SHA-256 digest.
/// Used for SSH host keys (over the public key wire blob) and TLS certificates (over the DER bytes).
public enum Fingerprint {
    public static func sha256(_ bytes: Data) -> String {
        "SHA256:" + unpaddedBase64(Data(SHA256.hash(data: bytes)))
    }

    /// Fingerprint of an OpenSSH public key line ("ssh-ed25519 AAAA… comment"); nil if it cannot be decoded.
    public static func ofOpenSSHPublicKey(_ line: String) -> String? {
        let parts = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
        guard parts.count >= 2, let blob = Data(base64Encoded: String(parts[1])), !blob.isEmpty else { return nil }
        return sha256(blob)
    }

    public static func unpaddedBase64(_ data: Data) -> String {
        var text = data.base64EncodedString()
        while text.hasSuffix("=") { text.removeLast() }
        return text
    }

    /// Compares two fingerprints, tolerating surrounding spaces, a missing "SHA256:" prefix and "=" padding.
    /// The base64 part is compared case-sensitively (it is base64, not hex).
    public static func matches(_ lhs: String, _ rhs: String) -> Bool {
        let a = normalized(lhs)
        let b = normalized(rhs)
        return !a.isEmpty && a == b
    }

    static func normalized(_ value: String) -> String {
        var text = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.lowercased().hasPrefix("sha256:") { text = String(text.dropFirst(7)) }
        while text.hasSuffix("=") { text.removeLast() }
        return text
    }
}

// MARK: - SSH wire format (RFC 4251 section 5)

enum SSHWireError: Error {
    case truncated
}

/// Reads SSH wire-format values from a byte array. Every read is bounds-checked.
struct SSHReader {
    private let bytes: [UInt8]
    private(set) var offset = 0

    init(_ data: Data) { bytes = [UInt8](data) }
    init(_ bytes: [UInt8]) { self.bytes = bytes }

    var remaining: Int { bytes.count - offset }

    mutating func readUInt32() throws -> UInt32 {
        guard remaining >= 4 else { throw SSHWireError.truncated }
        let value = UInt32(bytes[offset]) << 24 | UInt32(bytes[offset + 1]) << 16
            | UInt32(bytes[offset + 2]) << 8 | UInt32(bytes[offset + 3])
        offset += 4
        return value
    }

    mutating func readBytes(_ count: Int) throws -> [UInt8] {
        guard count >= 0, remaining >= count else { throw SSHWireError.truncated }
        let slice = Array(bytes[offset ..< offset + count])
        offset += count
        return slice
    }

    /// A length-prefixed `string` (arbitrary bytes).
    mutating func readString() throws -> [UInt8] {
        let length = try readUInt32()
        guard Int(length) <= remaining else { throw SSHWireError.truncated }
        return try readBytes(Int(length))
    }

    mutating func readText() throws -> String {
        guard let text = String(bytes: try readString(), encoding: .utf8) else { throw SSHWireError.truncated }
        return text
    }
}

/// Builds SSH wire-format values.
struct SSHWriter {
    private(set) var bytes: [UInt8] = []

    mutating func writeUInt32(_ value: UInt32) {
        bytes += [UInt8(truncatingIfNeeded: value >> 24), UInt8(truncatingIfNeeded: value >> 16),
                  UInt8(truncatingIfNeeded: value >> 8), UInt8(truncatingIfNeeded: value)]
    }

    mutating func writeString(_ value: [UInt8]) {
        writeUInt32(UInt32(value.count))
        bytes += value
    }

    mutating func writeString(_ value: String) {
        writeString(Array(value.utf8))
    }

    /// An `mpint` holding a non-negative integer given as big-endian magnitude.
    mutating func writeMPInt(_ magnitude: [UInt8]) {
        var value = Array(magnitude.drop(while: { $0 == 0 }))
        if let first = value.first, first & 0x80 != 0 { value.insert(0, at: 0) }
        writeString(value)
    }

    var data: Data { Data(bytes) }
}
