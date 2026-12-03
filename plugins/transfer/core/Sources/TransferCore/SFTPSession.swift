import Citadel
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

/// Pass-through handler placed in front of the SSH handler, only to get hold of the TCP channel so it can
/// be closed when the handshake fails or times out (Citadel leaves it open in that case).
final class ChannelCapture: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = ByteBuffer

    private let lock = NSLock()
    private var channel: Channel?

    func handlerAdded(context: ChannelHandlerContext) {
        let channel = context.channel
        lock.sync { self.channel = channel }
    }

    func closeChannel() {
        let channel = lock.sync { self.channel }
        channel?.close(promise: nil)
    }
}

/// An SFTP connection (Citadel's SFTP client over swift-nio-ssh).
///
/// Only swift-nio-ssh's built-in algorithms are enabled (Citadel's `SSHAlgorithms()` default adds none):
/// curve25519 / ECDH key exchange, AES-GCM, Ed25519 / ECDSA host keys, all implemented by CryptoKit.
final class SFTPRemoteSession: RemoteSession {
    private let client: SSHClient
    private let sftp: SFTPClient
    private let timeout: TimeInterval
    private let host: String
    private let port: Int

    private init(client: SSHClient, sftp: SFTPClient, timeout: TimeInterval, host: String, port: Int) {
        self.client = client
        self.sftp = sftp
        self.timeout = timeout
        self.host = host
        self.port = port
    }

    static func probe(host: String, port: Int, timeout: TimeInterval) async throws -> ProbeResult {
        let check = HostKeyCheck(mode: .probe)
        let capture = ChannelCapture()
        do {
            let client = try await Deadline.run(seconds: timeout, message: "\(host) did not respond in time.", onTimeout: { capture.closeChannel() }) {
                try await SSHClient.connect(
                    host: host,
                    port: port,
                    authenticationMethod: .custom(SingleOfferAuthDelegate(username: "codevia-probe", offer: .none)),
                    hostKeyValidator: .custom(check),
                    reconnect: .never,
                    channelHandlers: [capture],
                    connectTimeout: .milliseconds(Int64(timeout * 1000))
                )
            }
            // Not reached in practice: the probe always rejects the host key.
            try? await client.close()
        } catch {
            capture.closeChannel()
            if let seen = check.seen {
                return ProbeResult(fingerprint: seen.fingerprint, keyType: seen.keyType, trusted: nil)
            }
            throw SSHErrors.map(error, host: host, port: port)
        }
        capture.closeChannel()
        if let seen = check.seen {
            return ProbeResult(fingerprint: seen.fingerprint, keyType: seen.keyType, trusted: nil)
        }
        throw TransferError(.protocolError, "The server did not send a host key.")
    }

    static func connect(_ options: ConnectOptions) async throws -> SFTPRemoteSession {
        let offer = try SSHUserAuth.offer(for: options.auth)
        let check = HostKeyCheck(mode: .verify(expected: options.hostKeyFingerprint))
        let capture = ChannelCapture()
        let host = options.host
        let port = options.port
        let username = options.username
        let timeout = options.timeout

        let client: SSHClient
        do {
            client = try await Deadline.run(seconds: timeout + 5, message: "\(host) did not respond in time.", onTimeout: { capture.closeChannel() }) {
                try await SSHClient.connect(
                    host: host,
                    port: port,
                    authenticationMethod: .custom(SingleOfferAuthDelegate(username: username, offer: offer)),
                    hostKeyValidator: .custom(check),
                    reconnect: .never,
                    channelHandlers: [capture],
                    connectTimeout: .milliseconds(Int64(timeout * 1000))
                )
            }
        } catch {
            capture.closeChannel()
            if let rejection = check.rejection { throw rejection }
            throw SSHErrors.map(error, host: host, port: port)
        }

        do {
            let sftp = try await Deadline.run(seconds: timeout, message: "The server did not start SFTP in time.", onTimeout: { capture.closeChannel() }) {
                try await client.openSFTP()
            }
            return SFTPRemoteSession(client: client, sftp: sftp, timeout: timeout, host: host, port: port)
        } catch {
            try? await client.close()
            let mapped = SSHErrors.map(error, host: host, port: port)
            if mapped.code == .protocolError || mapped.code == .connectFailed {
                throw TransferError(mapped.code, "Signed in, but the server did not start SFTP. Check that SFTP is enabled for this account.")
            }
            throw mapped
        }
    }

    // MARK: Operations

    func list(path: String) async throws -> [RemoteEntry] {
        let names = try await run { try await self.sftp.listDirectory(atPath: path) }
        var entries: [RemoteEntry] = []
        for name in names {
            for component in name.components where component.filename != "." && component.filename != ".." {
                entries.append(Self.entry(for: component))
            }
        }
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
                    try await run { try await self.sftp.createDirectory(atPath: prefix) }
                } catch {
                    // Some servers answer a generic failure when the folder already exists.
                    if (try? await stat(prefix)) == .directory { continue }
                    throw error
                }
            }
        }
    }

    func upload(path: String, data: Data) async throws {
        let file = try await run { try await self.sftp.openFile(filePath: path, flags: [.write, .create, .truncate]) }
        do {
            // Written in blocks so the timeout applies to each block (inactivity), not to the whole file.
            let blockSize = 256 * 1024
            var offset = 0
            while offset < data.count {
                let end = min(offset + blockSize, data.count)
                let block = ByteBuffer(bytes: data[offset ..< end])
                let position = UInt64(offset)
                try await run { try await file.write(block, at: position) }
                offset = end
            }
            try await run { try await file.close() }
        } catch {
            _ = try? await run { try await file.close() }
            throw error
        }
    }

    func remove(path: String) async throws {
        do {
            try await run { try await self.sftp.remove(at: path) }
        } catch let error as TransferError where error.code == .notFound {
            return // already gone
        }
    }

    func close() async {
        _ = try? await Deadline.run(seconds: 5) { try await self.sftp.close() }
        _ = try? await Deadline.run(seconds: 5) { try await self.client.close() }
    }

    // MARK: Helpers

    private enum NodeState {
        case missing, directory, other
    }

    private func stat(_ path: String) async throws -> NodeState {
        do {
            let attributes = try await run { try await self.sftp.getAttributes(at: path) }
            guard let permissions = attributes.permissions else { return .directory }
            return permissions & 0o170000 == 0o040000 ? .directory : .other
        } catch let error as TransferError where error.code == .notFound {
            return .missing
        }
    }

    /// Runs one SFTP request with the session timeout; on timeout the connection is closed.
    private func run<T>(_ operation: @escaping @Sendable () async throws -> T) async throws -> T {
        let client = self.client
        do {
            return try await Deadline.run(seconds: timeout, onTimeout: { Task { try? await client.close() } }, operation)
        } catch {
            throw SSHErrors.map(error, host: host, port: port)
        }
    }

    static func entry(for component: SFTPPathComponent) -> RemoteEntry {
        let attributes = component.attributes
        var kind = RemoteEntry.Kind.other
        if let permissions = attributes.permissions {
            switch permissions & 0o170000 {
            case 0o040000: kind = .dir
            case 0o100000: kind = .file
            case 0o120000: kind = .link
            default: kind = .other
            }
        } else if let first = component.longname.first {
            kind = first == "d" ? .dir : first == "-" ? .file : first == "l" ? .link : .other
        }
        let mtime = attributes.accessModificationTime.map { Int64($0.modificationTime.timeIntervalSince1970) }
        return RemoteEntry(name: component.filename, type: kind, size: attributes.size ?? 0, mtime: mtime)
    }
}

/// Maps errors of Citadel / swift-nio-ssh / SwiftNIO to TransferError.
enum SSHErrors {
    static func map(_ error: Error, host: String, port: Int) -> TransferError {
        if let error = error as? TransferError { return error }
        if error is CancellationError { return TransferError(.cancelled, "The operation was cancelled.") }
        if let status = error as? SFTPMessage.Status { return fromStatus(status) }
        if let error = error as? SFTPError {
            switch error {
            case .errorStatus(let status):
                return fromStatus(status)
            case .connectionClosed:
                return TransferError(.connectFailed, "The SFTP connection was closed.")
            case .missingResponse:
                return TransferError(.timeout, "The SFTP server did not answer.")
            case .unsupportedVersion:
                return TransferError(.protocolError, "The server's SFTP version is not supported (version 3 is required).")
            default:
                return TransferError(.protocolError, "The SFTP server sent an unexpected response.")
            }
        }
        if let error = error as? SSHClientError {
            switch error {
            case .channelCreationFailed:
                return TransferError(.protocolError, "The server refused to open an SFTP session.")
            default:
                return TransferError(.authFailed, "The server rejected the user name or credentials.")
            }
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

    static func fromStatus(_ status: SFTPMessage.Status) -> TransferError {
        let text = TransferError.serverText(status.message)
        let detail = text.isEmpty ? "" : " (\(text))"
        switch status.errorCode {
        case .noSuchFile:
            return TransferError(.notFound, "No such file or folder\(detail).")
        case .permissionDenied:
            return TransferError(.permissionDenied, "Permission denied\(detail).")
        case .noConnection, .connectionLost:
            return TransferError(.connectFailed, "The SFTP connection was lost.")
        case .unsupportedOperation:
            return TransferError(.protocolError, "The server does not support this operation.")
        default:
            return TransferError(.protocolError, "The server reported an error\(detail).")
        }
    }
}
