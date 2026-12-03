import Capacitor
import Foundation
import TransferCore

/// Capacitor bridge for the Publish feature: SFTP / FTP / FTPS uploads to the user's own server and
/// binary-safe HTTPS requests. JS contract: src/publish/native.ts (registerPlugin('CodeviaTransfer')).
///
/// Every method runs only when the JavaScript side calls it in response to the user. Errors reject with
/// `code` (TransferErrorCode) and a short English message that never contains passwords or keys;
/// HOST_KEY_* and CERT_UNTRUSTED also carry `data.fingerprint`.
@objc(CodeviaTransferPlugin)
public class CodeviaTransferPlugin: CAPPlugin, CAPBridgedPlugin {
    public let identifier = "CodeviaTransferPlugin"
    public let jsName = "CodeviaTransfer"
    public let pluginMethods: [CAPPluginMethod] = [
        CAPPluginMethod(name: "probe", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "connect", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "list", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "mkdir", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "upload", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "remove", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "disconnect", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "generateKey", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "http", returnType: CAPPluginReturnPromise)
    ]

    private let service = TransferService()

    deinit {
        let service = self.service
        Task { await service.disconnectAll() }
    }

    // MARK: Connections

    @objc func probe(_ call: CAPPluginCall) {
        guard let transferProtocol = TransferProtocol(rawValue: call.getString("protocol") ?? ""),
              let host = call.getString("host"),
              let port = Self.integer(call.getValue("port")) else {
            return Self.reject(call, TransferError(.protocolError, "probe needs protocol, host and port."))
        }
        let timeout = TransferDefaults.timeout(fromMilliseconds: Self.number(call.getValue("timeoutMs")))
        let service = self.service
        Task {
            do {
                let result = try await service.probe(protocol: transferProtocol, host: host, port: port, timeout: timeout)
                var data: PluginCallResultData = ["fingerprint": result.fingerprint, "keyType": result.keyType]
                if let trusted = result.trusted { data["trusted"] = trusted }
                call.resolve(data)
            } catch {
                Self.reject(call, error)
            }
        }
    }

    @objc func connect(_ call: CAPPluginCall) {
        guard let transferProtocol = TransferProtocol(rawValue: call.getString("protocol") ?? ""),
              let host = call.getString("host"),
              let port = Self.integer(call.getValue("port")),
              let username = call.getString("username"),
              let authObject = call.getObject("auth") else {
            return Self.reject(call, TransferError(.protocolError, "connect needs protocol, host, port, username and auth."))
        }
        let auth: TransferAuth
        switch authObject["type"] as? String {
        case "password":
            guard let password = authObject["password"] as? String else {
                return Self.reject(call, TransferError(.protocolError, "auth.password is missing."))
            }
            auth = .password(password)
        case "key":
            guard let privateKey = authObject["privateKey"] as? String else {
                return Self.reject(call, TransferError(.protocolError, "auth.privateKey is missing."))
            }
            auth = .key(privateKey: privateKey, passphrase: authObject["passphrase"] as? String)
        default:
            return Self.reject(call, TransferError(.protocolError, "auth.type must be \"password\" or \"key\"."))
        }
        let options = ConnectOptions(
            transferProtocol: transferProtocol,
            host: host,
            port: port,
            username: username,
            auth: auth,
            hostKeyFingerprint: Self.nonEmpty(call.getString("hostKeyFingerprint")),
            certFingerprint: Self.nonEmpty(call.getString("certFingerprint")),
            timeout: TransferDefaults.timeout(fromMilliseconds: Self.number(call.getValue("timeoutMs")))
        )
        let service = self.service
        Task {
            do {
                let result = try await service.connect(options)
                var data: PluginCallResultData = ["sessionId": result.sessionId]
                if let banner = result.banner { data["banner"] = banner }
                call.resolve(data)
            } catch {
                Self.reject(call, error)
            }
        }
    }

    @objc func disconnect(_ call: CAPPluginCall) {
        guard let sessionId = call.getString("sessionId") else {
            return Self.reject(call, TransferError(.noSession, "sessionId is missing."))
        }
        let service = self.service
        Task {
            await service.disconnect(sessionId: sessionId)
            call.resolve()
        }
    }

    // MARK: File operations

    @objc func list(_ call: CAPPluginCall) {
        guard let target = Self.sessionAndPath(call) else { return }
        let (sessionId, path) = target
        let service = self.service
        Task {
            do {
                let entries = try await service.list(sessionId: sessionId, path: path)
                call.resolve(["entries": entries.map(Self.entryObject)])
            } catch {
                Self.reject(call, error)
            }
        }
    }

    @objc func mkdir(_ call: CAPPluginCall) {
        guard let target = Self.sessionAndPath(call) else { return }
        let (sessionId, path) = target
        let service = self.service
        Task {
            do {
                try await service.mkdir(sessionId: sessionId, path: path)
                call.resolve()
            } catch {
                Self.reject(call, error)
            }
        }
    }

    @objc func upload(_ call: CAPPluginCall) {
        guard let target = Self.sessionAndPath(call) else { return }
        let (sessionId, path) = target
        guard let encoded = call.getString("dataBase64"), let data = Data(base64Encoded: encoded) else {
            return Self.reject(call, TransferError(.protocolError, "dataBase64 is missing or not valid base64."))
        }
        let service = self.service
        Task {
            do {
                try await service.upload(sessionId: sessionId, path: path, data: data)
                call.resolve()
            } catch {
                Self.reject(call, error)
            }
        }
    }

    @objc func remove(_ call: CAPPluginCall) {
        guard let target = Self.sessionAndPath(call) else { return }
        let (sessionId, path) = target
        let service = self.service
        Task {
            do {
                try await service.remove(sessionId: sessionId, path: path)
                call.resolve()
            } catch {
                Self.reject(call, error)
            }
        }
    }

    // MARK: Keys and HTTP

    @objc func generateKey(_ call: CAPPluginCall) {
        let key = service.generateKey(comment: call.getString("comment"))
        call.resolve(["publicKey": key.publicKey, "privateKey": key.privateKey, "fingerprint": key.fingerprint])
    }

    @objc func http(_ call: CAPPluginCall) {
        guard let url = call.getString("url"), let method = call.getString("method") else {
            return Self.reject(call, TransferError(.protocolError, "http needs url and method."))
        }
        var headers: [String: String] = [:]
        for (name, value) in call.getObject("headers") ?? [:] {
            if let text = value as? String {
                headers[name] = text
            } else if let number = value as? NSNumber {
                headers[name] = number.stringValue
            }
        }
        var body: Data?
        if let encoded = call.getString("bodyBase64") {
            guard let decoded = Data(base64Encoded: encoded) else {
                return Self.reject(call, TransferError(.protocolError, "bodyBase64 is not valid base64."))
            }
            body = decoded
        }
        let options = HTTPRequestOptions(
            url: url,
            method: method,
            headers: headers,
            body: body,
            timeout: TransferDefaults.timeout(fromMilliseconds: Self.number(call.getValue("timeoutMs")))
        )
        let service = self.service
        Task {
            do {
                let response = try await service.http(options)
                call.resolve([
                    "status": response.status,
                    "headers": response.headers,
                    "bodyBase64": response.body.base64EncodedString(),
                    "url": response.url
                ])
            } catch {
                Self.reject(call, error)
            }
        }
    }

    // MARK: Helpers

    private static func sessionAndPath(_ call: CAPPluginCall) -> (String, String)? {
        guard let sessionId = call.getString("sessionId") else {
            reject(call, TransferError(.noSession, "sessionId is missing."))
            return nil
        }
        guard let path = call.getString("path") else {
            reject(call, TransferError(.protocolError, "path is missing."))
            return nil
        }
        return (sessionId, path)
    }

    private static func entryObject(_ entry: RemoteEntry) -> [String: Any] {
        var object: [String: Any] = [
            "name": entry.name,
            "type": entry.type.rawValue,
            "size": Double(entry.size)
        ]
        if let mtime = entry.mtime { object["mtime"] = Double(mtime) }
        return object
    }

    private static func reject(_ call: CAPPluginCall, _ error: Error) {
        let transferError = TransferError.wrap(error)
        var data: PluginCallResultData = [:]
        if let fingerprint = transferError.fingerprint { data["fingerprint"] = fingerprint }
        call.reject(transferError.message, transferError.code.rawValue, nil, data)
    }

    /// JS numbers arrive as NSNumber (or Int / Double after Capacitor's conversion).
    private static func number(_ value: JSValue?) -> Double? {
        guard let value else { return nil }
        switch value {
        case let number as NSNumber: return number.doubleValue
        case let integer as Int: return Double(integer)
        case let double as Double: return double
        default: return nil
        }
    }

    private static func integer(_ value: JSValue?) -> Int? {
        guard let number = number(value), number.isFinite, number == number.rounded(),
              number >= Double(Int32.min), number <= Double(Int32.max) else { return nil }
        return Int(number)
    }

    private static func nonEmpty(_ value: String?) -> String? {
        guard let value, !value.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
        return value
    }
}
