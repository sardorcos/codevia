import Foundation
import Security

/// What the TLS layer saw of the server certificate.
struct CertificateObservation: Equatable {
    let fingerprint: String
    /// Whether the system trusts the certificate for the expected host name.
    let trusted: Bool
}

/// The URLSession behind one FTP session's control and data connections (URLSessionStreamTask, so all TLS
/// is done by the operating system). It also decides whether to accept the server certificate.
final class FTPTransport: NSObject, URLSessionDelegate, URLSessionTaskDelegate, @unchecked Sendable {
    enum TrustMode {
        /// Record the certificate and continue (used by `probe`, which sends nothing but QUIT).
        case probe
        /// Accept a certificate the system trusts, or one whose fingerprint equals `pin`.
        case verify(pin: String?)
    }

    /// Host name certificates are checked against (the host the user entered), also for data connections
    /// opened to an address from a PASV reply.
    let tlsName: String
    private let trustMode: TrustMode
    private let lock = NSLock()
    private var lastObservation: CertificateObservation?
    private var rejectedObservation: CertificateObservation?
    private var acceptedFingerprints = Set<String>()
    private var session: URLSession?

    init(tlsName: String, trustMode: TrustMode) {
        self.tlsName = tlsName
        self.trustMode = trustMode
        super.init()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        queue.name = "codevia.transfer.ftp"
        session = URLSession(configuration: configuration, delegate: self, delegateQueue: queue)
    }

    /// The most recent certificate seen on any connection of this session.
    var lastCertificate: CertificateObservation? { lock.sync { lastObservation } }
    /// Set when a certificate was refused (CERT_UNTRUSTED).
    var rejectedCertificate: CertificateObservation? { lock.sync { rejectedObservation } }

    func openStream(host: String, port: Int) throws -> FTPStream {
        guard let session = lock.sync({ self.session }) else {
            throw TransferError(.connectFailed, "The connection is closed.")
        }
        return FTPStream(task: session.streamTask(withHostName: host, port: port))
    }

    /// Cancels all connections and releases the session (URLSession keeps its delegate alive until then).
    func invalidate() {
        let session = lock.sync { () -> URLSession? in
            let current = self.session
            self.session = nil
            return current
        }
        session?.invalidateAndCancel()
    }

    // MARK: Certificate trust

    func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        let (disposition, credential) = evaluate(challenge)
        completionHandler(disposition, credential)
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        let (disposition, credential) = evaluate(challenge)
        completionHandler(disposition, credential)
    }

    private func evaluate(_ challenge: URLAuthenticationChallenge) -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let trust = challenge.protectionSpace.serverTrust else {
            return (.performDefaultHandling, nil)
        }
        // Check the certificate against the host name the user entered.
        _ = SecTrustSetPolicies(trust, SecPolicyCreateSSL(true, tlsName as CFString))
        let trusted = SecTrustEvaluateWithError(trust, nil)
        guard let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate], let leaf = chain.first else {
            return (.cancelAuthenticationChallenge, nil)
        }
        let fingerprint = Fingerprint.sha256(SecCertificateCopyData(leaf) as Data)
        let observation = CertificateObservation(fingerprint: fingerprint, trusted: trusted)

        let accept: Bool = lock.sync {
            lastObservation = observation
            switch trustMode {
            case .probe:
                return true
            case .verify(let pin):
                let pinned = pin.map { Fingerprint.matches($0, fingerprint) } ?? false
                // A data connection may present the certificate already accepted on the control connection.
                if trusted || pinned || acceptedFingerprints.contains(fingerprint) {
                    acceptedFingerprints.insert(fingerprint)
                    return true
                }
                rejectedObservation = observation
                return false
            }
        }
        return accept ? (.useCredential, URLCredential(trust: trust)) : (.cancelAuthenticationChallenge, nil)
    }
}

/// async/await wrapper around one URLSessionStreamTask.
final class FTPStream: @unchecked Sendable {
    private let task: URLSessionStreamTask

    init(task: URLSessionStreamTask) {
        self.task = task
        task.resume()
    }

    /// Switches the connection to TLS; the handshake happens with the next read or write.
    func startTLS() {
        task.startSecureConnection()
    }

    /// Up to 64 KiB. Returns `atEOF == true` once the peer has closed its side.
    func read(timeout: TimeInterval) async throws -> (data: Data, atEOF: Bool) {
        try await withCheckedThrowingContinuation { continuation in
            task.readData(ofMinLength: 1, maxLength: 65536, timeout: timeout) { data, atEOF, error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume(returning: (data ?? Data(), atEOF))
                }
            }
        }
    }

    func write(_ data: Data, timeout: TimeInterval) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            task.write(data, timeout: timeout) { error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume()
                }
            }
        }
    }

    /// Ends the upload direction (the server sees end-of-file) after all queued writes.
    func closeWrite() {
        task.closeWrite()
    }

    func cancel() {
        task.cancel()
    }
}
