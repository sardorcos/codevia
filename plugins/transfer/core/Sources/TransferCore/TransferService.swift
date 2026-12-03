import Foundation

/// Entry point used by the Capacitor plugin. One method per plugin method in src/publish/native.ts.
///
/// Open connections are kept by session id (a UUID string). Operations on one session run strictly one
/// after another; different sessions work in parallel. Every connection is opened only on request.
public final class TransferService: @unchecked Sendable {
    private let lock = NSLock()
    private var sessions: [String: ManagedSession] = [:]

    public init() {}

    // MARK: probe / connect / disconnect

    /// SFTP: reads the host key without signing in. FTPS: reads the server certificate.
    public func probe(protocol transferProtocol: TransferProtocol, host: String, port: Int, timeout: TimeInterval) async throws -> ProbeResult {
        try Self.validate(host: host, port: port)
        switch transferProtocol {
        case .sftp:
            return try await SFTPRemoteSession.probe(host: host, port: port, timeout: timeout)
        case .ftp, .ftps, .ftpsImplicit:
            return try await FTPRemoteSession.probe(proto: transferProtocol, host: host, port: port, timeout: timeout)
        }
    }

    public func connect(_ options: ConnectOptions) async throws -> (sessionId: String, banner: String?) {
        try Self.validate(host: options.host, port: options.port)
        guard !options.username.isEmpty else { throw TransferError.invalidArgument("The user name is empty.") }
        let remote: RemoteSession
        let banner: String?
        switch options.transferProtocol {
        case .sftp:
            remote = try await SFTPRemoteSession.connect(options)
            banner = nil
        case .ftp, .ftps, .ftpsImplicit:
            let result = try await FTPRemoteSession.connect(options)
            remote = result.session
            banner = result.banner.isEmpty ? nil : result.banner
        }
        let sessionId = UUID().uuidString
        lock.sync { sessions[sessionId] = ManagedSession(remote: remote) }
        return (sessionId, banner)
    }

    /// Closes the connection. Disconnecting a session that is already closed does nothing.
    public func disconnect(sessionId: String) async {
        let session = lock.sync { sessions.removeValue(forKey: sessionId) }
        await session?.close()
    }

    /// Closes every open connection (e.g. when the plugin is torn down).
    public func disconnectAll() async {
        let all = lock.sync { () -> [ManagedSession] in
            let values = Array(sessions.values)
            sessions.removeAll()
            return values
        }
        for session in all { await session.close() }
    }

    // MARK: File operations

    public func list(sessionId: String, path: String) async throws -> [RemoteEntry] {
        try RemotePath.validate(path)
        return try await session(sessionId).run { try await $0.list(path: path) }
    }

    public func mkdir(sessionId: String, path: String) async throws {
        try RemotePath.validate(path)
        try await session(sessionId).run { try await $0.mkdir(path: path) }
    }

    public func upload(sessionId: String, path: String, data: Data) async throws {
        try RemotePath.validate(path)
        try await session(sessionId).run { try await $0.upload(path: path, data: data) }
    }

    public func remove(sessionId: String, path: String) async throws {
        try RemotePath.validate(path)
        try await session(sessionId).run { try await $0.remove(path: path) }
    }

    // MARK: Keys and HTTP

    public func generateKey(comment: String?) -> GeneratedKey {
        Ed25519Keys.generate(comment: comment)
    }

    public func http(_ options: HTTPRequestOptions) async throws -> HTTPResponseData {
        try await HTTPClient.send(options)
    }

    // MARK: Helpers

    private func session(_ sessionId: String) throws -> ManagedSession {
        guard let session = lock.sync({ sessions[sessionId] }) else {
            throw TransferError(.noSession, "This connection is closed. Connect again.")
        }
        return session
    }

    static func validate(host: String, port: Int) throws {
        let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed == host, host.count <= 253,
              !host.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) || $0 == " " || $0 == "/" }) else {
            throw TransferError.invalidArgument("The server address is not valid.")
        }
        guard (1 ... 65535).contains(port) else {
            throw TransferError.invalidArgument("The port must be between 1 and 65535.")
        }
    }
}

/// An open connection plus the queue that serialises its operations.
private final class ManagedSession: @unchecked Sendable {
    private let remote: RemoteSession
    private let runner = SerialRunner()

    init(remote: RemoteSession) {
        self.remote = remote
    }

    func run<T>(_ operation: @escaping (RemoteSession) async throws -> T) async throws -> T {
        let remote = self.remote
        do {
            return try await runner.run { try await operation(remote) }
        } catch {
            throw TransferError.wrap(error)
        }
    }

    func close() async {
        let remote = self.remote
        _ = try? await runner.run { await remote.close() }
    }
}
