import Foundation

/// Error codes of the plugin contract (`TransferErrorCode` in src/publish/native.ts).
public enum TransferErrorCode: String, Sendable, CaseIterable {
    case hostKeyUnknown = "HOST_KEY_UNKNOWN"
    case hostKeyMismatch = "HOST_KEY_MISMATCH"
    case certUntrusted = "CERT_UNTRUSTED"
    case authFailed = "AUTH_FAILED"
    case connectFailed = "CONNECT_FAILED"
    case timeout = "TIMEOUT"
    case notFound = "NOT_FOUND"
    case permissionDenied = "PERMISSION_DENIED"
    case tlsFailed = "TLS_FAILED"
    case protocolError = "PROTOCOL_ERROR"
    case noSession = "NO_SESSION"
    case cancelled = "CANCELLED"
}

/// The only error type that leaves this module.
///
/// `message` is short English text for the user. It must never contain passwords or key material:
/// messages are built from fixed strings plus host names, paths and text the server sent.
public struct TransferError: Error, CustomStringConvertible, Sendable {
    public let code: TransferErrorCode
    public let message: String
    /// The server's host key or certificate fingerprint (HOST_KEY_* and CERT_UNTRUSTED).
    public let fingerprint: String?

    public init(_ code: TransferErrorCode, _ message: String, fingerprint: String? = nil) {
        self.code = code
        self.message = message
        self.fingerprint = fingerprint
    }

    public var description: String { "\(code.rawValue): \(message)" }

    /// Converts any error into a TransferError. Errors that were not mapped by the protocol code
    /// become a generic CONNECT_FAILED (their description is not shown, it may be too technical).
    public static func wrap(_ error: Error) -> TransferError {
        if let error = error as? TransferError { return error }
        if error is CancellationError { return TransferError(.cancelled, "The operation was cancelled.") }
        return TransferError(.connectFailed, "The connection failed.")
    }

    static func invalidArgument(_ message: String) -> TransferError {
        TransferError(.protocolError, message)
    }

    /// Text received from a server, made safe to show: control characters removed, at most `limit` characters.
    static func serverText(_ text: String, limit: Int = 200) -> String {
        var scalars = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            if CharacterSet.controlCharacters.contains(scalar) {
                scalars.append(" ")
            } else {
                scalars.append(scalar)
            }
            if scalars.count >= limit { break }
        }
        return String(scalars).trimmingCharacters(in: .whitespaces)
    }
}

extension TransferError {
    /// Maps errors of URLSession / CFNetwork / Security that are not tied to a specific protocol step.
    static func fromNetwork(_ error: Error, host: String, port: Int) -> TransferError {
        if let error = error as? TransferError { return error }
        if error is CancellationError { return TransferError(.cancelled, "The operation was cancelled.") }
        let ns = error as NSError
        switch ns.domain {
        case NSURLErrorDomain:
            switch ns.code {
            case NSURLErrorTimedOut:
                return TransferError(.timeout, "\(host) did not respond in time.")
            case NSURLErrorCannotFindHost, NSURLErrorDNSLookupFailed:
                return TransferError(.connectFailed, "Could not find the server \(host).")
            case NSURLErrorCannotConnectToHost:
                return TransferError(.connectFailed, "Could not connect to \(host) on port \(port).")
            case NSURLErrorNetworkConnectionLost:
                return TransferError(.connectFailed, "The connection to \(host) was lost.")
            case NSURLErrorNotConnectedToInternet, NSURLErrorDataNotAllowed, NSURLErrorInternationalRoamingOff:
                return TransferError(.connectFailed, "No internet connection.")
            case NSURLErrorSecureConnectionFailed, NSURLErrorServerCertificateHasBadDate,
                 NSURLErrorServerCertificateUntrusted, NSURLErrorServerCertificateHasUnknownRoot,
                 NSURLErrorServerCertificateNotYetValid, NSURLErrorClientCertificateRejected,
                 NSURLErrorClientCertificateRequired, NSURLErrorAppTransportSecurityRequiresSecureConnection:
                return TransferError(.tlsFailed, "The secure (TLS) connection to \(host) failed.")
            case NSURLErrorCancelled:
                return TransferError(.cancelled, "The operation was cancelled.")
            default:
                return TransferError(.connectFailed, "Network error \(ns.code) while talking to \(host).")
            }
        case NSOSStatusErrorDomain:
            // Secure Transport / Network.framework TLS errors are in the -9800 ... -9899 range.
            if (-9899 ... -9800).contains(ns.code) {
                return TransferError(.tlsFailed, "The secure (TLS) connection to \(host) failed (\(ns.code)).")
            }
            return TransferError(.connectFailed, "Network error \(ns.code) while talking to \(host).")
        case NSPOSIXErrorDomain:
            if ns.code == Int(ETIMEDOUT) {
                return TransferError(.timeout, "\(host) did not respond in time.")
            }
            if ns.code == Int(ECONNREFUSED) {
                return TransferError(.connectFailed, "\(host) refused the connection on port \(port).")
            }
            return TransferError(.connectFailed, "Could not connect to \(host) on port \(port).")
        default:
            return TransferError(.connectFailed, "Could not connect to \(host) on port \(port).")
        }
    }
}
