import Foundation
import NIOCore
import NIOPosix
import NIOSSH

/// Captures the server's host key during the key exchange and accepts or rejects it.
/// Host key verification is mandatory: without a confirmed fingerprint the connection is refused.
final class HostKeyCheck: NIOSSHClientServerAuthenticationDelegate {
    enum Mode {
        /// Record the key, then abort the handshake (nothing is authenticated).
        case probe
        /// Continue only if the key matches `expected`.
        case verify(expected: String?)
    }

    struct Seen: Equatable {
        let fingerprint: String
        let keyType: String
    }

    private let mode: Mode
    private let lock = NSLock()
    private var seenKey: Seen?
    private var rejectionError: TransferError?

    init(mode: Mode) {
        self.mode = mode
    }

    var seen: Seen? { lock.sync { seenKey } }
    var rejection: TransferError? { lock.sync { rejectionError } }

    func validateHostKey(hostKey: NIOSSHPublicKey, validationCompletePromise: EventLoopPromise<Void>) {
        let line = String(openSSHPublicKey: hostKey)
        let keyType = line.split(separator: " ").first.map(String.init) ?? "unknown"
        guard let fingerprint = Fingerprint.ofOpenSSHPublicKey(line) else {
            validationCompletePromise.fail(TransferError(.protocolError, "The server sent a host key that could not be read."))
            return
        }

        var rejection: TransferError?
        switch mode {
        case .probe:
            rejection = TransferError(.hostKeyUnknown, "Host key read; the probe does not sign in.", fingerprint: fingerprint)
        case .verify(let expected):
            if let expected {
                if !Fingerprint.matches(expected, fingerprint) {
                    rejection = TransferError(
                        .hostKeyMismatch,
                        "The server's host key does not match the saved fingerprint. If the server was not reinstalled, someone may be intercepting the connection.",
                        fingerprint: fingerprint
                    )
                }
            } else {
                rejection = TransferError(.hostKeyUnknown, "Check and confirm the server's host key fingerprint first.", fingerprint: fingerprint)
            }
        }

        lock.sync {
            seenKey = Seen(fingerprint: fingerprint, keyType: keyType)
            rejectionError = rejection
        }
        if let rejection {
            validationCompletePromise.fail(rejection)
        } else {
            validationCompletePromise.succeed(())
        }
    }
}

/// An SFTP connection: the plugin's own SFTP version 3 client (SFTPWire.swift, SSHTransport.swift) on
/// swift-nio-ssh.
///
/// Only swift-nio-ssh's built-in algorithms are used: curve25519 / ECDH key exchange, AES-GCM, Ed25519 /
/// ECDSA host keys, all implemented by CryptoKit. RSA user keys are signed by Security.framework.
final class SFTPRemoteSession: RemoteSession {
    /// Data bytes per WRITE request, and how many WRITE requests are kept in flight.
    static let writeChunkSize = 32 * 1024
    static let writeWindow = 4

    private let connection: SSHConnection
    private let sftp: SFTPChannelClient
    private let timeout: TimeInterval
    private let host: String
    private let port: Int

    private init(connection: SSHConnection, sftp: SFTPChannelClient, timeout: TimeInterval, host: String, port: Int) {
        self.connection = connection
        self.sftp = sftp
        self.timeout = timeout
        self.host = host
        self.port = port
    }

    static func probe(host: String, port: Int, timeout: TimeInterval) async throws -> ProbeResult {
        let check = HostKeyCheck(mode: .probe)
        let box = ChannelBox()
        do {
            let connection = try await Deadline.run(seconds: timeout, message: "\(host) did not respond in time.", onTimeout: { box.close() }) {
                try await SSHConnection.connect(
                    host: host, port: port, connectTimeout: timeout,
                    userAuthDelegate: SingleOfferAuthDelegate(username: "codevia-probe", offer: .none),
                    hostKeyDelegate: check, box: box
                )
            }
            // Not reached in practice: the probe always rejects the host key.
            await connection.close()
        } catch {
            box.close()
            if let seen = check.seen {
                return ProbeResult(fingerprint: seen.fingerprint, keyType: seen.keyType, trusted: nil)
            }
            throw SSHErrors.map(error, host: host, port: port)
        }
        box.close()
        if let seen = check.seen {
            return ProbeResult(fingerprint: seen.fingerprint, keyType: seen.keyType, trusted: nil)
        }
        throw TransferError(.protocolError, "The server did not send a host key.")
    }

    static func connect(_ options: ConnectOptions) async throws -> SFTPRemoteSession {
        let offer = try SSHUserAuth.offer(for: options.auth)
        let check = HostKeyCheck(mode: .verify(expected: options.hostKeyFingerprint))
        let box = ChannelBox()
        let host = options.host
        let port = options.port
        let username = options.username
        let timeout = options.timeout

        let connection: SSHConnection
        do {
            connection = try await Deadline.run(seconds: timeout + 5, message: "\(host) did not respond in time.", onTimeout: { box.close() }) {
                try await SSHConnection.connect(
                    host: host, port: port, connectTimeout: timeout,
                    userAuthDelegate: SingleOfferAuthDelegate(username: username, offer: offer),
                    hostKeyDelegate: check, box: box
                )
            }
        } catch {
            box.close()
            if let rejection = check.rejection { throw rejection }
            throw SSHErrors.map(error, host: host, port: port)
        }

        do {
            let sftp = try await Deadline.run(seconds: timeout, message: "The server did not start SFTP in time.", onTimeout: { box.close() }) {
                try await connection.openSFTP()
            }
            return SFTPRemoteSession(connection: connection, sftp: sftp, timeout: timeout, host: host, port: port)
        } catch {
            await connection.close()
            let mapped = SSHErrors.map(error, host: host, port: port)
            if mapped.code == .protocolError || mapped.code == .connectFailed {
                throw TransferError(mapped.code, "Signed in, but the server did not start SFTP. Check that SFTP is enabled for this account.")
            }
            throw mapped
        }
    }

    // MARK: Operations

    func list(path: String) async throws -> [RemoteEntry] {
        let handle = try Self.expectHandle(try await request(.opendir(path: path)))
        var entries: [RemoteEntry] = []
        do {
            readLoop: while true {
                let reply = try await request(.readdir(handle: handle))
                switch reply {
                case .name(_, let names):
                    for name in names where name.filename != "." && name.filename != ".." {
                        entries.append(Self.entry(for: name))
                    }
                case .status(_, let code, _) where code == SFTPStatus.eof:
                    break readLoop
                default:
                    try Self.expectOK(reply)
                    throw SFTPChannelError.unexpectedReply
                }
            }
        } catch {
            _ = try? await request(.close(handle: handle))
            throw SSHErrors.map(error, host: host, port: port)
        }
        // The directory handle is always released.
        try Self.expectOK(try await request(.close(handle: handle)))
        return entries
    }

    func mkdir(path: String) async throws {
        if try await stat(path) == .directory { return }
        for prefix in RemotePath.prefixes(path) {
            switch try await stat(prefix) {
            case .directory:
                continue
            case .other:
                throw TransferError(.protocolError, "\(prefix) exists but is not a folder.")
            case .missing:
                do {
                    try Self.expectOK(try await request(.mkdir(path: prefix)))
                } catch {
                    // Some servers answer a generic failure when the folder already exists.
                    if (try? await stat(prefix)) == .directory { continue }
                    throw error
                }
            }
        }
    }

    func upload(path: String, data: Data) async throws {
        let flags = SFTPOpenFlags.write | SFTPOpenFlags.create | SFTPOpenFlags.truncate
        let handle = try Self.expectHandle(try await request(.open(path: path, flags: flags)))
        do {
            // Several WRITE requests are kept in flight; the timeout applies to each reply (inactivity).
            var inFlight: [EventLoopFuture<SFTPResponse>] = []
            var offset = 0
            while offset < data.count {
                let end = min(offset + Self.writeChunkSize, data.count)
                let chunk = data.subdata(in: offset ..< end)
                inFlight.append(sftp.send(.write(handle: handle, offset: UInt64(offset), data: chunk)))
                offset = end
                if inFlight.count >= Self.writeWindow {
                    try Self.expectOK(try await wait(inFlight.removeFirst()))
                }
            }
            for future in inFlight {
                try Self.expectOK(try await wait(future))
            }
        } catch {
            _ = try? await request(.close(handle: handle))
            throw SSHErrors.map(error, host: host, port: port)
        }
        try Self.expectOK(try await request(.close(handle: handle)))
    }

    func remove(path: String) async throws {
        do {
            try Self.expectOK(try await request(.remove(path: path)))
        } catch let error as TransferError where error.code == .notFound {
            return // already gone
        }
    }

    func close() async {
        await sftp.close()
        await connection.close()
    }

    // MARK: Helpers

    private enum NodeState {
        case missing, directory, other
    }

    private func stat(_ path: String) async throws -> NodeState {
        let reply = try await request(.stat(path: path))
        switch reply {
        case .attrs(_, let attributes):
            guard let kind = attributes.kind else { return .directory }
            return kind == .dir ? .directory : .other
        case .status(_, let code, _) where code == SFTPStatus.noSuchFile:
            return .missing
        default:
            try Self.expectOK(reply)
            throw SSHErrors.map(SFTPChannelError.unexpectedReply, host: host, port: port)
        }
    }

    /// Sends one request and waits for its reply.
    private func request(_ request: SFTPRequest) async throws -> SFTPResponse {
        try await wait(sftp.send(request))
    }

    /// Waits for a reply with the session timeout; on timeout the connection is closed.
    private func wait(_ future: EventLoopFuture<SFTPResponse>) async throws -> SFTPResponse {
        let channel = connection.channel
        do {
            return try await Deadline.run(seconds: timeout, onTimeout: { channel.close(promise: nil) }) {
                try await future.get()
            }
        } catch {
            throw SSHErrors.map(error, host: host, port: port)
        }
    }

    /// Accepts SSH_FX_OK; any other status becomes the matching TransferError.
    static func expectOK(_ reply: SFTPResponse) throws {
        guard case .status(_, let code, let message) = reply else {
            throw TransferError(.protocolError, "The SFTP server sent an unexpected response.")
        }
        if code != SFTPStatus.ok { throw SSHErrors.fromStatus(code: code, message: message) }
    }

    static func expectHandle(_ reply: SFTPResponse) throws -> [UInt8] {
        if case .handle(_, let handle) = reply { return handle }
        try expectOK(reply)
        throw TransferError(.protocolError, "The SFTP server sent an unexpected response.")
    }

    static func entry(for name: SFTPNameEntry) -> RemoteEntry {
        let attributes = name.attributes
        var kind = attributes.kind ?? .other
        if attributes.kind == nil, let first = name.longname.first {
            kind = first == "d" ? .dir : first == "-" ? .file : first == "l" ? .link : .other
        }
        let mtime = attributes.modificationTime.map { Int64($0) }
        return RemoteEntry(name: name.filename, type: kind, size: attributes.size ?? 0, mtime: mtime)
    }
}

/// Maps errors of the SFTP client, swift-nio-ssh and SwiftNIO to TransferError.
enum SSHErrors {
    static func map(_ error: Error, host: String, port: Int) -> TransferError {
        if let error = error as? TransferError { return error }
        if error is CancellationError { return TransferError(.cancelled, "The operation was cancelled.") }
        if let error = error as? SFTPChannelError {
            switch error {
            case .subsystemRefused:
                return TransferError(.protocolError, "The server refused to start SFTP for this account.")
            case .unsupportedVersion(let version):
                return TransferError(.protocolError, "The server's SFTP version \(version) is not supported (version 3 is required).")
            case .closed:
                return TransferError(.connectFailed, "The connection to \(host) was closed.")
            case .malformed, .unexpectedReply:
                return TransferError(.protocolError, "The SFTP server sent an unexpected response.")
            }
        }
        if error is SFTPWireError {
            return TransferError(.protocolError, "The SFTP server sent an unexpected response.")
        }
        if let error = error as? NIOSSHError {
            if error.type == .keyExchangeNegotiationFailure {
                return TransferError(
                    .protocolError,
                    "The server offers no supported encryption. Codevia needs AES-GCM and an Ed25519 or ECDSA host key (standard in OpenSSH)."
                )
            }
            if error.type == .channelSetupRejected {
                return TransferError(.protocolError, "The server refused to open an SFTP session.")
            }
            if error.type == .tcpShutdown {
                return TransferError(.connectFailed, "\(host) closed the connection.")
            }
            return TransferError(.protocolError, "SSH protocol error (\(error.type)).")
        }
        if let error = error as? NIOConnectionError {
            if error.connectionErrors.isEmpty {
                return TransferError(.connectFailed, "Could not find the server \(host).")
            }
            return TransferError(.connectFailed, "Could not connect to \(host) on port \(port).")
        }
        if let error = error as? ChannelError {
            if case .connectTimeout = error {
                return TransferError(.timeout, "\(host) did not respond in time.")
            }
            return TransferError(.connectFailed, "The connection to \(host) was closed.")
        }
        if error is IOError {
            return TransferError(.connectFailed, "Could not connect to \(host) on port \(port).")
        }
        return TransferError(.connectFailed, "The SSH connection to \(host) failed.")
    }

    static func fromStatus(code: UInt32, message: String) -> TransferError {
        let text = TransferError.serverText(message)
        let detail = text.isEmpty ? "" : " (\(text))"
        switch code {
        case SFTPStatus.noSuchFile:
            return TransferError(.notFound, "No such file or folder\(detail).")
        case SFTPStatus.permissionDenied:
            return TransferError(.permissionDenied, "Permission denied\(detail).")
        case SFTPStatus.noConnection, SFTPStatus.connectionLost:
            return TransferError(.connectFailed, "The SFTP connection was lost.")
        case SFTPStatus.operationUnsupported:
            return TransferError(.protocolError, "The server does not support this operation.")
        default:
            return TransferError(.protocolError, "The server reported an error\(detail).")
        }
    }
}
