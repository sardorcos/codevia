import Foundation

/// The FTP control connection: sends commands, reads replies.
final class FTPControl {
    private let stream: FTPStream
    private var parser = FTPReplyParser()
    private var pending: [FTPReply] = []
    let timeout: TimeInterval

    init(stream: FTPStream, timeout: TimeInterval) {
        self.stream = stream
        self.timeout = timeout
    }

    func startTLS() {
        stream.startTLS()
    }

    func readReply(timeout overrideTimeout: TimeInterval? = nil) async throws -> FTPReply {
        while pending.isEmpty {
            let chunk = try await stream.read(timeout: overrideTimeout ?? timeout)
            if !chunk.data.isEmpty { pending += parser.feed(chunk.data) }
            if chunk.atEOF && pending.isEmpty {
                throw TransferError(.connectFailed, "The server closed the connection.")
            }
        }
        return pending.removeFirst()
    }

    func send(_ command: String) async throws {
        // Paths are validated by the caller; this is a second line of defence against command injection.
        guard !command.unicodeScalars.contains(where: { $0 == "\r" || $0 == "\n" }) else {
            throw TransferError.invalidArgument("The command contains a line break.")
        }
        try await stream.write(Data((command + "\r\n").utf8), timeout: timeout)
    }

    /// Sends a command and returns its first reply.
    func command(_ command: String) async throws -> FTPReply {
        try await send(command)
        return try await readReply()
    }

    func cancel() {
        stream.cancel()
    }
}

/// An FTP or FTPS connection (RFC 959, RFC 2428, RFC 3659, RFC 4217) over URLSessionStreamTask.
///
/// Passive mode only (EPSV, then PASV), binary mode, TLS on control and data connections for FTPS.
final class FTPRemoteSession: RemoteSession {
    private let transport: FTPTransport
    private let control: FTPControl
    private let host: String
    private let port: Int
    private let timeout: TimeInterval
    private let protectData: Bool
    private var features: Set<String> = []
    private var useEPSV = true
    private var useMLSD = false
    private var homeDirectory: String?
    private var closed = false

    private init(transport: FTPTransport, control: FTPControl, host: String, port: Int, timeout: TimeInterval, protectData: Bool) {
        self.transport = transport
        self.control = control
        self.host = host
        self.port = port
        self.timeout = timeout
        self.protectData = protectData
    }

    // MARK: Connect / probe

    static func connect(_ options: ConnectOptions) async throws -> (session: FTPRemoteSession, banner: String) {
        guard case .password(let password) = options.auth else {
            throw TransferError(.authFailed, "FTP servers only accept password sign-in. Use SFTP for SSH keys.")
        }
        let proto = options.transferProtocol
        let transport = FTPTransport(tlsName: options.host, trustMode: .verify(pin: options.certFingerprint))
        let session: FTPRemoteSession
        do {
            let control = FTPControl(stream: try transport.openStream(host: options.host, port: options.port), timeout: options.timeout)
            session = FTPRemoteSession(transport: transport, control: control, host: options.host, port: options.port,
                                       timeout: options.timeout, protectData: proto.usesTLS)
        } catch {
            transport.invalidate()
            throw error
        }
        do {
            let banner = try await session.open(proto: proto, username: options.username, password: password)
            return (session, banner)
        } catch {
            let mapped = session.mapError(error)
            await session.close()
            throw mapped
        }
    }

    static func probe(proto: TransferProtocol, host: String, port: Int, timeout: TimeInterval) async throws -> ProbeResult {
        guard proto.usesTLS else {
            throw TransferError(.protocolError, "Plain FTP has no host key or certificate to check.")
        }
        let transport = FTPTransport(tlsName: host, trustMode: .probe)
        defer { transport.invalidate() }
        let control = FTPControl(stream: try transport.openStream(host: host, port: port), timeout: timeout)
        var failure: Error?
        do {
            if proto == .ftpsImplicit { control.startTLS() }
            _ = try await Self.readGreeting(control)
            if proto == .ftps {
                let auth = try await control.command("AUTH TLS")
                try Self.requireAuthTLS(auth)
                control.startTLS()
            }
            // The TLS handshake runs with this exchange; the certificate is recorded by the transport.
            _ = try? await control.command("QUIT")
        } catch {
            failure = error
        }
        control.cancel()
        if let certificate = transport.lastCertificate {
            return ProbeResult(fingerprint: certificate.fingerprint, keyType: "x509", trusted: certificate.trusted)
        }
        if let failure {
            throw TransferError.fromNetwork(failure, host: host, port: port)
        }
        throw TransferError(.tlsFailed, "The server did not present a TLS certificate.")
    }

    private static func readGreeting(_ control: FTPControl) async throws -> FTPReply {
        var greeting = try await control.readReply()
        while greeting.code == 120 { // "service ready in nnn minutes"
            greeting = try await control.readReply()
        }
        guard greeting.code == 220 else {
            if greeting.code == 421 {
                throw TransferError(.connectFailed, "The server is not accepting connections: \(TransferError.serverText(greeting.message))")
            }
            throw TransferError(.protocolError, "This does not look like an FTP server (\(TransferError.serverText(greeting.message))).")
        }
        return greeting
    }

    private static func requireAuthTLS(_ reply: FTPReply) throws {
        guard reply.code == 234 else {
            throw TransferError(.tlsFailed, "The server does not support FTPS (AUTH TLS was refused). Use plain FTP only on a network you trust, or SFTP.")
        }
    }

    /// Greeting, TLS, login and session options. Returns the greeting text.
    private func open(proto: TransferProtocol, username: String, password: String) async throws -> String {
        if proto == .ftpsImplicit { control.startTLS() }
        let greeting = try await Self.readGreeting(control)
        if proto == .ftps {
            let auth = try await control.command("AUTH TLS")
            try Self.requireAuthTLS(auth)
            control.startTLS()
        }

        var reply = try await control.command("USER " + username)
        if reply.code == 331 || reply.code == 332 {
            reply = try await control.command("PASS " + password)
        }
        switch reply.code {
        case 230, 202:
            break
        case 530, 430, 331, 332:
            throw TransferError(.authFailed, "The server rejected the user name or password.")
        case 421:
            throw TransferError(.connectFailed, "The server closed the connection: \(TransferError.serverText(reply.message))")
        default:
            throw TransferError(.protocolError, "Sign-in failed: \(TransferError.serverText(reply.message))")
        }

        if protectData {
            _ = try await control.command("PBSZ 0")
            let prot = try await control.command("PROT P")
            guard prot.isSuccess else {
                throw TransferError(.tlsFailed, "The server refused encrypted data connections (PROT P).")
            }
        }

        let feat = try await control.command("FEAT")
        features = FTPListing.parseFeatures(feat)
        useMLSD = features.contains("MLSD")
        if features.contains("UTF8") {
            _ = try await control.command("OPTS UTF8 ON")
        }
        let type = try await control.command("TYPE I")
        guard type.isSuccess else {
            throw TransferError(.protocolError, "The server refused binary mode: \(TransferError.serverText(type.message))")
        }
        let pwd = try await control.command("PWD")
        if pwd.code == 257 { homeDirectory = FTPListing.parsePWD(pwd.text) }
        return TransferError.serverText(greeting.message, limit: 500)
    }

    // MARK: Operations

    func list(path: String) async throws -> [RemoteEntry] {
        do {
            if useMLSD {
                switch try await retrieve("MLSD " + path) {
                case .data(let data):
                    return FTPListing.parseMLSD(Self.decode(data))
                case .unsupported:
                    useMLSD = false
                }
            }
            switch try await retrieve("LIST " + path) {
            case .data(let data):
                return FTPListing.parseLIST(Self.decode(data))
            case .unsupported:
                throw TransferError(.protocolError, "The server cannot list folders.")
            }
        } catch {
            throw mapError(error)
        }
    }

    func mkdir(path: String) async throws {
        do {
            if try await directoryExists(path) { return }
            for prefix in RemotePath.prefixes(path) {
                let reply = try await control.command("MKD " + prefix)
                if reply.isSuccess { continue }
                // Usually "550 File exists"; check instead of trusting the wording.
                if try await directoryExists(prefix) { continue }
                throw replyError(reply, action: "create the folder \(prefix)")
            }
        } catch {
            throw mapError(error)
        }
    }

    func upload(path: String, data: Data) async throws {
        do {
            try await store(path: path, data: data)
        } catch {
            throw mapError(error)
        }
    }

    func remove(path: String) async throws {
        do {
            let reply = try await control.command("DELE " + path)
            if reply.isSuccess { return }
            if reply.code == 550 || reply.code == 450 {
                // A missing file is not an error, but 550 also means "permission denied": ask the server.
                let size = try await control.command("SIZE " + path)
                if size.code == 213 {
                    throw TransferError(.permissionDenied, "Could not delete \(path): \(TransferError.serverText(reply.message))")
                }
                if size.code == 550 || Self.saysMissing(reply.message) || Self.saysMissing(size.message) { return }
                throw TransferError(.permissionDenied, "Could not delete \(path): \(TransferError.serverText(reply.message))")
            }
            throw replyError(reply, action: "delete \(path)")
        } catch {
            throw mapError(error)
        }
    }

    func close() async {
        guard !closed else { return }
        closed = true
        _ = try? await Deadline.run(seconds: 3) { [control] in
            try await control.send("QUIT")
            _ = try await control.readReply(timeout: 3)
        }
        control.cancel()
        transport.invalidate()
    }

    // MARK: Data connections

    private enum Retrieval {
        case data(Data)
        case unsupported
    }

    /// Opens a passive data connection: EPSV first, PASV if the server does not support it.
    private func openDataConnection() async throws -> FTPStream {
        var dataHost = host
        var dataPort: Int?
        if useEPSV {
            let reply = try await control.command("EPSV")
            if reply.code == 229, let port = FTPPassive.parseEPSV(reply.text) {
                dataPort = port
            } else {
                useEPSV = false
            }
        }
        if dataPort == nil {
            let reply = try await control.command("PASV")
            guard reply.code == 227, let target = FTPPassive.parsePASV(reply.text) else {
                throw TransferError(.protocolError, "The server did not accept passive mode: \(TransferError.serverText(reply.message))")
            }
            dataHost = FTPPassive.dataHost(announced: target.host, controlHost: host)
            dataPort = target.port
        }
        guard let port = dataPort else {
            throw TransferError(.protocolError, "The server did not provide a data connection.")
        }
        let stream = try transport.openStream(host: dataHost, port: port)
        if protectData { stream.startTLS() }
        return stream
    }

    /// Starts reading the data connection right away. Besides collecting LIST/MLSD output, a pending read
    /// makes the TLS handshake start immediately, which servers that handshake before sending the
    /// 150 reply (vsftpd) need; otherwise both sides would wait for each other.
    private func startReader(_ stream: FTPStream, readTimeout: TimeInterval) -> Task<Data, Error> {
        Task {
            var collected = Data()
            while true {
                let chunk = try await stream.read(timeout: readTimeout)
                collected.append(chunk.data)
                if chunk.atEOF { return collected }
            }
        }
    }

    private func retrieve(_ command: String) async throws -> Retrieval {
        let stream = try await openDataConnection()
        defer { stream.cancel() }
        let reader = startReader(stream, readTimeout: timeout)
        let start = try await control.command(command)
        guard start.isPreliminary else {
            reader.cancel()
            if [500, 501, 502, 504].contains(start.code) { return .unsupported }
            throw replyError(start, action: "list the folder")
        }
        var dataError: Error?
        var received = Data()
        do {
            received = try await reader.value
        } catch {
            dataError = error
        }
        // Close our side right away: some servers (test.rebex.net) wait for it before sending 226.
        // closeWrite() has no effect once the read side has ended, so the task is cancelled (an orderly close).
        stream.cancel()
        let done = try await control.readReply()
        guard done.isSuccess else {
            if protectData, let dataError, mapError(dataError).code == .tlsFailed || Self.mentionsTLS(done) {
                throw Self.dataTLSError(reply: done)
            }
            throw replyError(done, action: "list the folder")
        }
        // Some servers end TLS data connections without a TLS close; the 226 reply confirms the transfer.
        return .data(received)
    }

    private func store(path: String, data: Data) async throws {
        let stream = try await openDataConnection()
        defer { stream.cancel() }
        // Nothing arrives on an upload connection; the reader only drives the TLS handshake (see startReader).
        let reader = startReader(stream, readTimeout: 86_400)
        defer { reader.cancel() }
        let start = try await control.command("STOR " + path)
        guard start.isPreliminary else {
            throw replyError(start, action: "upload \(path)")
        }
        do {
            if data.isEmpty && protectData {
                // Nothing to send, but the server still expects a TLS handshake on the data connection before
                // the close. An empty write completes only once the secure connection is established.
                try await stream.write(Data(), timeout: timeout)
            }
            let blockSize = 64 * 1024
            var offset = 0
            while offset < data.count {
                let end = min(offset + blockSize, data.count)
                try await stream.write(data.subdata(in: offset ..< end), timeout: timeout)
                offset = end
            }
            // Signals end-of-file to the server once the queued data is sent.
            finishDataConnection(stream)
        } catch {
            stream.cancel()
            let reply = try? await control.readReply(timeout: min(timeout, 10))
            let mapped = mapError(error)
            if mapped.code == .certUntrusted { throw mapped }
            if protectData, mapped.code == .tlsFailed || Self.mentionsTLS(reply) { throw Self.dataTLSError(reply: reply) }
            if let reply, !reply.isSuccess { throw replyError(reply, action: "upload \(path)") }
            throw mapped
        }
        let done = try await control.readReply()
        guard done.isSuccess else {
            if protectData, Self.mentionsTLS(done) { throw Self.dataTLSError(reply: done) }
            throw replyError(done, action: "upload \(path)")
        }
    }

    /// Ends a data connection gracefully. On a plain connection closing the write side sends the FIN. On a TLS
    /// connection URLSessionStreamTask does not pass a write-side close through TLS, so the task is cancelled,
    /// which closes TLS and TCP in an orderly way after the data already written (verified against pyftpdlib).
    private func finishDataConnection(_ stream: FTPStream) {
        if protectData {
            stream.cancel()
        } else {
            stream.closeWrite()
        }
    }

    /// CWD into the directory and back. FTP has no portable "is this a directory" command.
    private func directoryExists(_ path: String) async throws -> Bool {
        let reply = try await control.command("CWD " + path)
        guard reply.isSuccess else { return false }
        _ = try await control.command("CWD " + (homeDirectory ?? "/"))
        return true
    }

    // MARK: Errors

    private static func dataTLSError(reply: FTPReply?) -> TransferError {
        var message = "The server rejected the encrypted data connection. It may require TLS session reuse, which iOS cannot provide for FTPS data connections. Use SFTP, or turn off session reuse on the server (vsftpd: require_ssl_reuse=NO)."
        if let reply { message += " Server said: \(TransferError.serverText(reply.message))" }
        return TransferError(.tlsFailed, message)
    }

    private func replyError(_ reply: FTPReply, action: String) -> TransferError {
        let text = TransferError.serverText(reply.message)
        if protectData, [425, 426, 435, 522, 534].contains(reply.code) || ((400 ..< 600).contains(reply.code) && Self.mentionsTLS(reply)) {
            return Self.dataTLSError(reply: reply)
        }
        switch reply.code {
        case 530, 532:
            return TransferError(.authFailed, "Not signed in: \(text)")
        case 550 where Self.saysMissing(text):
            return TransferError(.notFound, "Could not \(action): \(text)")
        case 550, 553, 552, 450, 451, 452:
            return TransferError(.permissionDenied, "Could not \(action): \(text)")
        case 421:
            return TransferError(.connectFailed, "The server closed the connection: \(text)")
        case 425, 426:
            return TransferError(.connectFailed, "The data connection failed: \(text)")
        case 522:
            return Self.dataTLSError(reply: reply)
        default:
            return TransferError(.protocolError, "Could not \(action): \(text) (\(reply.code))")
        }
    }

    /// Replies that point at a TLS problem on the data connection (vsftpd: "522 SSL connection failed: session reuse required").
    private static func mentionsTLS(_ reply: FTPReply?) -> Bool {
        guard let reply else { return false }
        if reply.code == 522 { return true }
        let lower = reply.message.lowercased()
        return lower.contains("ssl") || lower.contains("tls") || lower.contains("reuse") || lower.contains("resumption")
    }

    private static func saysMissing(_ text: String) -> Bool {
        let lower = text.lowercased()
        return ["no such file", "not found", "does not exist", "doesn't exist", "cannot find", "can't find"].contains { lower.contains($0) }
    }

    func mapError(_ error: Error) -> TransferError {
        // A refused certificate explains whatever failure followed (the connection is cut during the handshake).
        if let rejected = transport.rejectedCertificate {
            return TransferError(
                .certUntrusted,
                "The server's certificate is not trusted by iOS (self-signed, expired or for another name). Check its fingerprint before trusting it.",
                fingerprint: rejected.fingerprint
            )
        }
        if let error = error as? TransferError { return error }
        return TransferError.fromNetwork(error, host: host, port: port)
    }

    private static func decode(_ data: Data) -> String {
        String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) ?? ""
    }
}
