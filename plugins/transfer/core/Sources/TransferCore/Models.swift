import Foundation

/// `TransferProtocol` in native.ts.
public enum TransferProtocol: String, Sendable, CaseIterable {
    case sftp
    case ftp
    /// Explicit FTPS: plain connection (usually port 21), then AUTH TLS.
    case ftps
    /// Implicit FTPS: TLS from the first byte (usually port 990).
    case ftpsImplicit = "ftps-implicit"

    var usesTLS: Bool { self == .ftps || self == .ftpsImplicit }
}

/// `TransferAuth` in native.ts.
public enum TransferAuth: Sendable {
    case password(String)
    /// OpenSSH private key text, PEM (PKCS#1 / PKCS#8, unencrypted), or `ed25519-seed:<base64>`.
    case key(privateKey: String, passphrase: String?)
}

/// `ConnectOptions` in native.ts.
public struct ConnectOptions: Sendable {
    public var transferProtocol: TransferProtocol
    public var host: String
    public var port: Int
    public var username: String
    public var auth: TransferAuth
    /// SFTP: the host key fingerprint the user accepted ("SHA256:…").
    public var hostKeyFingerprint: String?
    /// FTPS: fingerprint of a certificate the user chose to trust although the system does not.
    public var certFingerprint: String?
    /// Seconds. Used for connecting and as the inactivity limit of every later operation.
    public var timeout: TimeInterval

    public init(
        transferProtocol: TransferProtocol,
        host: String,
        port: Int,
        username: String,
        auth: TransferAuth,
        hostKeyFingerprint: String? = nil,
        certFingerprint: String? = nil,
        timeout: TimeInterval = TransferDefaults.timeout
    ) {
        self.transferProtocol = transferProtocol
        self.host = host
        self.port = port
        self.username = username
        self.auth = auth
        self.hostKeyFingerprint = hostKeyFingerprint
        self.certFingerprint = certFingerprint
        self.timeout = timeout
    }
}

public enum TransferDefaults {
    /// Default timeout in seconds when the caller gives none.
    public static let timeout: TimeInterval = 30
    /// Accepted range for caller-supplied timeouts, in seconds.
    public static let timeoutRange: ClosedRange<TimeInterval> = 1 ... 600

    /// Turns an optional `timeoutMs` from JavaScript into seconds within `timeoutRange`.
    public static func timeout(fromMilliseconds ms: Double?) -> TimeInterval {
        guard let ms, ms.isFinite, ms > 0 else { return timeout }
        return min(max(ms / 1000, timeoutRange.lowerBound), timeoutRange.upperBound)
    }
}

/// Result of `probe`.
public struct ProbeResult: Sendable, Equatable {
    /// "SHA256:<base64 without padding>".
    public let fingerprint: String
    /// "ssh-ed25519", "ecdsa-sha2-nistp256", … or "x509" for FTPS.
    public let keyType: String
    /// FTPS only: whether the system trusts the certificate for this host name.
    public let trusted: Bool?

    public init(fingerprint: String, keyType: String, trusted: Bool?) {
        self.fingerprint = fingerprint
        self.keyType = keyType
        self.trusted = trusted
    }
}

/// `RemoteEntry` in native.ts.
public struct RemoteEntry: Sendable, Equatable {
    public enum Kind: String, Sendable {
        case file, dir, link, other
    }

    public let name: String
    public let type: Kind
    public let size: UInt64
    /// Seconds since 1970, when the server reports it.
    public let mtime: Int64?

    public init(name: String, type: Kind, size: UInt64, mtime: Int64?) {
        self.name = name
        self.type = type
        self.size = size
        self.mtime = mtime
    }
}

/// Result of `generateKey`.
public struct GeneratedKey: Sendable {
    /// "ssh-ed25519 AAAA… comment"
    public let publicKey: String
    /// "ed25519-seed:<base64 of the 32-byte seed>"
    public let privateKey: String
    public let fingerprint: String
}

/// `HttpRequestOptions` in native.ts.
public struct HTTPRequestOptions: Sendable {
    public var url: String
    public var method: String
    public var headers: [String: String]
    public var body: Data?
    public var timeout: TimeInterval

    public init(url: String, method: String, headers: [String: String] = [:], body: Data? = nil, timeout: TimeInterval = TransferDefaults.timeout) {
        self.url = url
        self.method = method
        self.headers = headers
        self.body = body
        self.timeout = timeout
    }
}

/// `HttpResponseData` in native.ts.
public struct HTTPResponseData: Sendable {
    public let status: Int
    /// Header names in lower case.
    public let headers: [String: String]
    public let body: Data
    /// Final URL after redirects.
    public let url: String
}

/// Operations every open connection supports. Implementations are not thread-safe on their own:
/// TransferService runs at most one operation per session at a time.
protocol RemoteSession: AnyObject {
    func list(path: String) async throws -> [RemoteEntry]
    func mkdir(path: String) async throws
    func upload(path: String, data: Data) async throws
    func remove(path: String) async throws
    /// Closes the connection. Never throws; safe to call more than once.
    func close() async
}
