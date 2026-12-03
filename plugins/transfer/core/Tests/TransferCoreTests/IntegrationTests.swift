import Foundation
import XCTest
@testable import TransferCore

// Integration tests against real servers. Each test is skipped unless its environment variables are set;
// .github/workflows/transfer.yml starts the servers (plugins/transfer/test-servers) and sets them.

enum TestEnv {
    static func value(_ name: String) -> String? {
        guard let value = ProcessInfo.processInfo.environment[name], !value.isEmpty else { return nil }
        return value
    }

    static func string(_ name: String) throws -> String {
        guard let value = value(name) else { throw XCTSkip("Set \(name) to run this integration test.") }
        return value
    }

    static func int(_ name: String) throws -> Int {
        guard let value = Int(try string(name)) else { throw XCTSkip("\(name) is not a number.") }
        return value
    }

    static func file(_ name: String) throws -> String {
        try String(contentsOfFile: try string(name), encoding: .utf8)
    }
}

/// Runs `operation` and checks that it fails with `code`. Returns the error for further checks.
@discardableResult
func expectTransferError(
    _ code: TransferErrorCode,
    file: StaticString = #filePath,
    line: UInt = #line,
    _ operation: () async throws -> Void
) async -> TransferError? {
    do {
        try await operation()
        XCTFail("expected \(code.rawValue), but the operation succeeded", file: file, line: line)
        return nil
    } catch let error as TransferError {
        XCTAssertEqual(error.code, code, error.message, file: file, line: line)
        return error
    } catch {
        XCTFail("expected TransferError \(code.rawValue), got \(error)", file: file, line: line)
        return nil
    }
}

/// mkdir (nested, twice) → upload (binary, empty, replace) → list → remove (twice) → list.
/// `diskPath` maps a remote path to the file on this machine, to compare the uploaded bytes.
func exerciseFileOperations(
    _ service: TransferService,
    sessionId: String,
    base: String,
    diskPath: ((String) -> String)? = nil
) async throws {
    let directory = base + "/nested/deeper"
    try await service.mkdir(sessionId: sessionId, path: directory)
    try await service.mkdir(sessionId: sessionId, path: directory) // an existing folder is not an error

    let payload = Data((0 ..< 300_000).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ 7) })
    let filePath = directory + "/data.bin"
    try await service.upload(sessionId: sessionId, path: filePath, data: Data("first version".utf8))
    try await service.upload(sessionId: sessionId, path: filePath, data: payload) // replaces it
    try await service.upload(sessionId: sessionId, path: directory + "/empty.txt", data: Data())

    let entries = try await service.list(sessionId: sessionId, path: directory)
    let file = entries.first { $0.name == "data.bin" }
    XCTAssertEqual(file?.type, .file)
    XCTAssertEqual(file?.size, UInt64(payload.count))
    XCTAssertEqual(entries.first { $0.name == "empty.txt" }?.size, 0)
    XCTAssertFalse(entries.contains { $0.name == "." || $0.name == ".." })

    let parent = try await service.list(sessionId: sessionId, path: base + "/nested")
    XCTAssertEqual(parent.first { $0.name == "deeper" }?.type, .dir)

    if let diskPath {
        let onDisk = try Data(contentsOf: URL(fileURLWithPath: diskPath(filePath)))
        XCTAssertEqual(onDisk, payload, "uploaded bytes differ")
    }

    try await service.remove(sessionId: sessionId, path: filePath)
    try await service.remove(sessionId: sessionId, path: filePath) // a missing file is not an error
    let after = try await service.list(sessionId: sessionId, path: directory)
    XCTAssertNil(after.first { $0.name == "data.bin" })
    XCTAssertNotNil(after.first { $0.name == "empty.txt" })
}

final class SFTPIntegrationTests: XCTestCase {
    private let host = "127.0.0.1"

    /// asyncssh server: password and public key auth, SFTP rooted in CODEVIA_SFTP_ROOT.
    func testSFTPHostKeyPasswordAndFiles() async throws {
        let port = try TestEnv.int("CODEVIA_SFTP_PORT")
        let user = try TestEnv.string("CODEVIA_SFTP_USER")
        let password = try TestEnv.string("CODEVIA_SFTP_PASSWORD")
        let root = try TestEnv.string("CODEVIA_SFTP_ROOT")
        let service = TransferService()

        let probe = try await service.probe(protocol: .sftp, host: host, port: port, timeout: 10)
        XCTAssertEqual(probe.keyType, "ssh-ed25519")
        XCTAssertNil(probe.trusted)
        if let expected = TestEnv.value("CODEVIA_SFTP_HOSTKEY_FP") {
            XCTAssertEqual(probe.fingerprint, expected, "fingerprint differs from ssh-keygen -l")
        }

        func options(_ auth: TransferAuth, fingerprint: String?) -> ConnectOptions {
            ConnectOptions(transferProtocol: .sftp, host: host, port: port, username: user, auth: auth,
                           hostKeyFingerprint: fingerprint, timeout: 15)
        }

        let unknown = await expectTransferError(.hostKeyUnknown) {
            _ = try await service.connect(options(.password(password), fingerprint: nil))
        }
        XCTAssertEqual(unknown?.fingerprint, probe.fingerprint)

        let mismatch = await expectTransferError(.hostKeyMismatch) {
            _ = try await service.connect(options(.password(password), fingerprint: "SHA256:" + String(repeating: "A", count: 43)))
        }
        XCTAssertEqual(mismatch?.fingerprint, probe.fingerprint)

        let wrongPassword = await expectTransferError(.authFailed) {
            _ = try await service.connect(options(.password(password + "-wrong"), fingerprint: probe.fingerprint))
        }
        XCTAssertFalse(wrongPassword?.message.contains(password) ?? true, "the message must not contain the password")

        let session = try await service.connect(options(.password(password), fingerprint: probe.fingerprint))
        try await exerciseFileOperations(service, sessionId: session.sessionId, base: "codevia-\(UUID().uuidString)") {
            root + "/" + $0
        }
        await service.disconnect(sessionId: session.sessionId)
        await expectTransferError(.noSession) {
            _ = try await service.list(sessionId: session.sessionId, path: ".")
        }
    }

    func testSFTPKeyAuthentication() async throws {
        let port = try TestEnv.int("CODEVIA_SFTP_PORT")
        let user = try TestEnv.string("CODEVIA_SFTP_USER")
        let keys: [(String, String)] = [
            ("ed25519-seed (generateKey format)", try TestEnv.string("CODEVIA_SFTP_SEED_KEY")),
            ("OpenSSH ed25519", try TestEnv.file("CODEVIA_SFTP_ED25519_KEY_FILE")),
            ("OpenSSH ECDSA P-256", try TestEnv.file("CODEVIA_SFTP_ECDSA_KEY_FILE"))
        ]
        let service = TransferService()
        let fingerprint = try await service.probe(protocol: .sftp, host: host, port: port, timeout: 10).fingerprint

        func options(_ key: String) -> ConnectOptions {
            ConnectOptions(transferProtocol: .sftp, host: host, port: port, username: user,
                           auth: .key(privateKey: key, passphrase: nil), hostKeyFingerprint: fingerprint, timeout: 15)
        }

        for (label, key) in keys {
            do {
                let session = try await service.connect(options(key))
                _ = try await service.list(sessionId: session.sessionId, path: ".")
                await service.disconnect(sessionId: session.sessionId)
            } catch {
                XCTFail("\(label): \(error)")
            }
        }

        // A key the server does not know.
        await expectTransferError(.authFailed) {
            _ = try await service.connect(options(Ed25519Keys.generate(comment: nil).privateKey))
        }
    }

    /// OpenSSH sshd (started with sudo on the macOS runner): RSA keys signed with rsa-sha2-256.
    func testRSAKeysAgainstOpenSSH() async throws {
        let port = try TestEnv.int("CODEVIA_SSHD_PORT")
        let user = try TestEnv.string("CODEVIA_SSHD_USER")
        let root = try TestEnv.string("CODEVIA_SSHD_ROOT")
        let keys = [try TestEnv.file("CODEVIA_SSHD_RSA_KEY_FILE"), try TestEnv.file("CODEVIA_SSHD_RSA_PEM_FILE")]
        let service = TransferService()
        let probe = try await service.probe(protocol: .sftp, host: host, port: port, timeout: 10)
        print("sshd host key: \(probe.keyType) \(probe.fingerprint)")

        for (index, key) in keys.enumerated() {
            let session = try await service.connect(ConnectOptions(
                transferProtocol: .sftp, host: host, port: port, username: user,
                auth: .key(privateKey: key, passphrase: nil), hostKeyFingerprint: probe.fingerprint, timeout: 15
            ))
            if index == 0 {
                try await exerciseFileOperations(service, sessionId: session.sessionId, base: root + "/codevia-\(UUID().uuidString)") { $0 }
            } else {
                _ = try await service.list(sessionId: session.sessionId, path: root)
            }
            await service.disconnect(sessionId: session.sessionId)
        }
    }
}

final class FTPIntegrationTests: XCTestCase {
    private let host = "127.0.0.1"

    private func options(_ proto: TransferProtocol, port: Int, password: String? = nil, pin: String? = nil) throws -> ConnectOptions {
        ConnectOptions(
            transferProtocol: proto, host: host, port: port,
            username: try TestEnv.string("CODEVIA_FTP_USER"),
            auth: .password(try password ?? TestEnv.string("CODEVIA_FTP_PASSWORD")),
            certFingerprint: pin, timeout: 15
        )
    }

    func testPlainFTP() async throws {
        let port = try TestEnv.int("CODEVIA_FTP_PORT")
        let root = try TestEnv.string("CODEVIA_FTP_ROOT")
        let service = TransferService()

        await expectTransferError(.protocolError) {
            _ = try await service.probe(protocol: .ftp, host: self.host, port: port, timeout: 10)
        }
        await expectTransferError(.authFailed) {
            _ = try await service.connect(try self.options(.ftp, port: port, password: "wrong-password"))
        }
        await expectTransferError(.authFailed) {
            var keyOptions = try self.options(.ftp, port: port)
            keyOptions.auth = .key(privateKey: Fixtures.seedPrivateKey, passphrase: nil)
            _ = try await service.connect(keyOptions)
        }

        let session = try await service.connect(try options(.ftp, port: port))
        XCTAssertNotNil(session.banner)
        try await exerciseFileOperations(service, sessionId: session.sessionId, base: "codevia-\(UUID().uuidString)") {
            root + "/" + $0
        }
        await service.disconnect(sessionId: session.sessionId)
    }

    func testExplicitFTPS() async throws {
        try await runFTPS(.ftps, port: try TestEnv.int("CODEVIA_FTPS_PORT"))
    }

    func testImplicitFTPS() async throws {
        try await runFTPS(.ftpsImplicit, port: try TestEnv.int("CODEVIA_FTPS_IMPLICIT_PORT"))
    }

    private func runFTPS(_ proto: TransferProtocol, port: Int) async throws {
        let root = try TestEnv.string("CODEVIA_FTP_ROOT")
        let service = TransferService()

        let probe = try await service.probe(protocol: proto, host: host, port: port, timeout: 10)
        XCTAssertEqual(probe.keyType, "x509")
        XCTAssertEqual(probe.trusted, false, "a self-signed certificate must not be trusted")
        if let expected = TestEnv.value("CODEVIA_FTPS_CERT_FP") {
            XCTAssertEqual(probe.fingerprint, expected, "fingerprint differs from the DER SHA-256")
        }

        let untrusted = await expectTransferError(.certUntrusted) {
            _ = try await service.connect(try self.options(proto, port: port))
        }
        XCTAssertEqual(untrusted?.fingerprint, probe.fingerprint)

        await expectTransferError(.certUntrusted) {
            _ = try await service.connect(try self.options(proto, port: port, pin: "SHA256:" + String(repeating: "B", count: 43)))
        }
        await expectTransferError(.authFailed) {
            _ = try await service.connect(try self.options(proto, port: port, password: "wrong-password", pin: probe.fingerprint))
        }

        let session = try await service.connect(try options(proto, port: port, pin: probe.fingerprint))
        try await exerciseFileOperations(service, sessionId: session.sessionId, base: "codevia-\(UUID().uuidString)") {
            root + "/" + $0
        }
        await service.disconnect(sessionId: session.sessionId)
    }
}

/// test.rebex.net: a public, read-only demo server (user "demo", password "password") that App Review can
/// use. Network problems skip these tests; protocol problems fail them.
final class RebexIntegrationTests: XCTestCase {
    private let host = "test.rebex.net"

    override func setUpWithError() throws {
        guard TestEnv.value("CODEVIA_REBEX") == "1" else { throw XCTSkip("Set CODEVIA_REBEX=1 to test against test.rebex.net.") }
    }

    private func skipIfUnreachable<T>(_ operation: () async throws -> T) async throws -> T {
        do {
            return try await operation()
        } catch let error as TransferError where error.code == .connectFailed || error.code == .timeout {
            throw XCTSkip("test.rebex.net is not reachable: \(error.message)")
        }
    }

    func testRebexSFTP() async throws {
        let service = TransferService()
        let probe = try await skipIfUnreachable { try await service.probe(protocol: .sftp, host: host, port: 22, timeout: 20) }
        print("REBEX SFTP host key: \(probe.keyType) \(probe.fingerprint)")
        let session = try await service.connect(ConnectOptions(
            transferProtocol: .sftp, host: host, port: 22, username: "demo", auth: .password("password"),
            hostKeyFingerprint: probe.fingerprint, timeout: 20
        ))
        let entries = try await service.list(sessionId: session.sessionId, path: "/")
        print("REBEX SFTP /: \(entries.map { "\($0.name)(\($0.type.rawValue),\($0.size))" }.sorted())")
        XCTAssertFalse(entries.isEmpty)
        await service.disconnect(sessionId: session.sessionId)
    }

    func testRebexExplicitFTPS() async throws {
        try await runFTPS(.ftps, port: 21)
    }

    func testRebexImplicitFTPS() async throws {
        try await runFTPS(.ftpsImplicit, port: 990)
    }

    private func runFTPS(_ proto: TransferProtocol, port: Int) async throws {
        let service = TransferService()
        let probe = try await skipIfUnreachable { try await service.probe(protocol: proto, host: host, port: port, timeout: 20) }
        print("REBEX \(proto.rawValue) certificate: \(probe.fingerprint) trusted=\(probe.trusted.map(String.init(describing:)) ?? "nil")")
        let session = try await service.connect(ConnectOptions(
            transferProtocol: proto, host: host, port: port, username: "demo", auth: .password("password"),
            certFingerprint: probe.trusted == true ? nil : probe.fingerprint, timeout: 20
        ))
        print("REBEX \(proto.rawValue) banner: \(session.banner ?? "")")
        defer { Task { await service.disconnect(sessionId: session.sessionId) } }
        // Sign-in over TLS must work. test.rebex.net requires TLS session reuse on the data connection,
        // which URLSessionStreamTask cannot provide, so listing is expected to fail with a clear TLS_FAILED.
        do {
            let entries = try await service.list(sessionId: session.sessionId, path: "/")
            print("REBEX \(proto.rawValue) /: \(entries.map { "\($0.name)(\($0.type.rawValue),\($0.size))" }.sorted())")
            XCTAssertFalse(entries.isEmpty)
        } catch let error as TransferError {
            print("REBEX \(proto.rawValue) list: \(error.code.rawValue): \(error.message)")
            XCTAssertEqual(error.code, .tlsFailed)
            XCTAssertTrue(error.message.contains("session reuse"), error.message)
        }
    }

    func testRebexPlainFTP() async throws {
        let service = TransferService()
        let session = try await skipIfUnreachable {
            try await service.connect(ConnectOptions(transferProtocol: .ftp, host: host, port: 21, username: "demo",
                                                     auth: .password("password"), timeout: 20))
        }
        let entries = try await service.list(sessionId: session.sessionId, path: "/")
        print("REBEX ftp /: \(entries.map { "\($0.name)(\($0.type.rawValue),\($0.size))" }.sorted())")
        XCTAssertFalse(entries.isEmpty)
        await service.disconnect(sessionId: session.sessionId)
    }

    func testHTTPS() async throws {
        let service = TransferService()
        let response = try await skipIfUnreachable {
            try await service.http(HTTPRequestOptions(url: "https://www.apple.com/library/test/success.html", method: "GET", timeout: 20))
        }
        XCTAssertEqual(response.status, 200)
        XCTAssertNotNil(response.headers["content-type"])
        XCTAssertTrue(response.headers.keys.allSatisfy { $0 == $0.lowercased() })
        XCTAssertTrue(String(data: response.body, encoding: .utf8)?.contains("Success") ?? false)
    }
}
