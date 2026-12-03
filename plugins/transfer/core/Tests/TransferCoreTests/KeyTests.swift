import CryptoKit
import Foundation
import NIOCore
import NIOSSH
import XCTest
@testable import TransferCore

final class FingerprintTests: XCTestCase {
    func testOpenSSHFingerprints() {
        XCTAssertEqual(Fingerprint.ofOpenSSHPublicKey(Fixtures.ed25519PublicKey), Fixtures.ed25519Fingerprint)
        XCTAssertEqual(Fingerprint.ofOpenSSHPublicKey(Fixtures.rsaPublicKey), Fixtures.rsaFingerprint)
        XCTAssertEqual(Fingerprint.ofOpenSSHPublicKey(Fixtures.ecdsaPublicKey), Fixtures.ecdsaFingerprint)
        XCTAssertEqual(Fingerprint.ofOpenSSHPublicKey(Fixtures.seedPublicKey), Fixtures.seedFingerprint)
        XCTAssertNil(Fingerprint.ofOpenSSHPublicKey("ssh-ed25519"))
        XCTAssertNil(Fingerprint.ofOpenSSHPublicKey("ssh-ed25519 !!!notbase64"))
    }

    func testFormatHasNoPadding() {
        let value = Fingerprint.sha256(Data("abc".utf8))
        // SHA-256("abc") = ba7816bf…; base64 "ungWv48Bz+pBQUDeXa4iI7ADYaOWF3qctBD/YfIAFa0="
        XCTAssertEqual(value, "SHA256:ungWv48Bz+pBQUDeXa4iI7ADYaOWF3qctBD/YfIAFa0")
    }

    func testMatchingIsTolerantButExact() {
        let fp = Fixtures.ed25519Fingerprint
        XCTAssertTrue(Fingerprint.matches(fp, fp))
        XCTAssertTrue(Fingerprint.matches(" \(fp)= ", fp))
        XCTAssertTrue(Fingerprint.matches(String(fp.dropFirst("SHA256:".count)), fp))
        XCTAssertFalse(Fingerprint.matches(fp.lowercased(), fp))
        XCTAssertFalse(Fingerprint.matches("", ""))
        XCTAssertFalse(Fingerprint.matches(Fixtures.rsaFingerprint, fp))
    }
}

final class KeyTests: XCTestCase {
    func testSeedRoundTripAndPublicKeyEncoding() throws {
        guard case .ed25519(let key) = try PrivateKeyParser.parse(Fixtures.seedPrivateKey) else {
            return XCTFail("expected an Ed25519 key")
        }
        XCTAssertEqual(key.rawRepresentation, Data(1 ... 32))
        let described = Ed25519Keys.describe(key, comment: nil)
        XCTAssertEqual(described.publicKey, Fixtures.seedPublicKey)
        XCTAssertEqual(described.privateKey, Fixtures.seedPrivateKey)
        XCTAssertEqual(described.fingerprint, Fixtures.seedFingerprint)
    }

    func testGenerateKey() throws {
        let generated = Ed25519Keys.generate(comment: "  my\nphone  ")
        XCTAssertTrue(generated.privateKey.hasPrefix("ed25519-seed:"))
        XCTAssertTrue(generated.publicKey.hasPrefix("ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAI"))
        XCTAssertTrue(generated.publicKey.hasSuffix(" my phone"))
        XCTAssertEqual(Fingerprint.ofOpenSSHPublicKey(generated.publicKey), generated.fingerprint)
        guard case .ed25519(let key) = try PrivateKeyParser.parse(generated.privateKey) else {
            return XCTFail("expected an Ed25519 key")
        }
        XCTAssertEqual(Ed25519Keys.describe(key, comment: "my phone").publicKey, generated.publicKey)
        XCTAssertNotEqual(Ed25519Keys.generate(comment: nil).privateKey, generated.privateKey)
        XCTAssertEqual(Ed25519Keys.generate(comment: nil).publicKey.split(separator: " ").count, 2)
    }

    func testOpenSSHEd25519() throws {
        guard case .ed25519(let key) = try PrivateKeyParser.parse(Fixtures.pem("OPENSSH PRIVATE KEY", Fixtures.ed25519Body)) else {
            return XCTFail("expected an Ed25519 key")
        }
        let line = Ed25519Keys.describe(key, comment: "fixture@codevia").publicKey
        XCTAssertEqual(line, Fixtures.ed25519PublicKey)
    }

    func testOpenSSHRSAMatchesPKCS1() throws {
        guard case .rsa(let fromOpenSSH) = try PrivateKeyParser.parse(Fixtures.pem("OPENSSH PRIVATE KEY", Fixtures.rsaOpenSSHBody)) else {
            return XCTFail("expected an RSA key")
        }
        // The CRT exponents are recomputed by BigMath; the DER must equal what OpenSSL wrote.
        let expected = try XCTUnwrap(Data(base64Encoded: Fixtures.rsaPKCS1DERBase64))
        XCTAssertEqual(try fromOpenSSH.pkcs1PrivateKeyDER(), expected)
        XCTAssertEqual(Fingerprint.sha256(Data(fromOpenSSH.sshPublicBlob)), Fixtures.rsaFingerprint)

        guard case .rsa(let fromPEM) = try PrivateKeyParser.parse(Fixtures.pem("RSA PRIVATE KEY", Fixtures.rsaPKCS1Body)) else {
            return XCTFail("expected an RSA key")
        }
        XCTAssertEqual(fromPEM, fromOpenSSH)

        guard case .rsa(let fromPKCS8) = try PrivateKeyParser.parse(Fixtures.pem("PRIVATE KEY", Fixtures.rsaPKCS8Body)) else {
            return XCTFail("expected an RSA key")
        }
        XCTAssertEqual(fromPKCS8, fromOpenSSH)
    }

    func testRSASignsWithSecurityFramework() throws {
        guard case .rsa(let components) = try PrivateKeyParser.parse(Fixtures.pem("OPENSSH PRIVATE KEY", Fixtures.rsaOpenSSHBody)) else {
            return XCTFail("expected an RSA key")
        }
        let key = try RSASHA256PrivateKey(components: components)
        let message = Data("session id and user auth request".utf8)
        let signature = try key.signature(for: message)
        XCTAssertEqual(signature.rawRepresentation.count, 256)
        XCTAssertTrue(key.publicKey.isValidSignature(signature, for: message))
        XCTAssertFalse(key.publicKey.isValidSignature(signature, for: Data("tampered".utf8)))

        // Wire format: string "rsa-sha2-256" is written by swift-nio-ssh, then string(signature).
        var buffer = ByteBufferAllocator().buffer(capacity: 300)
        let written = signature.write(to: &buffer)
        XCTAssertEqual(written, 4 + 256)
        XCTAssertEqual(buffer.readInteger(as: UInt32.self), 256)

        // The public key blob carries e and n as mpints, like "ssh-rsa".
        var expected = SSHWriter()
        expected.writeMPInt(components.publicExponent)
        expected.writeMPInt(components.modulus)
        XCTAssertEqual(key.publicKey.rawRepresentation, expected.data)

        // swift-nio-ssh accepts it as a user key.
        _ = NIOSSHPrivateKey(custom: key)
    }

    func testOpenSSHECDSA() throws {
        guard case .p256(let key) = try PrivateKeyParser.parse(Fixtures.pem("OPENSSH PRIVATE KEY", Fixtures.ecdsaBody)) else {
            return XCTFail("expected a P-256 key")
        }
        XCTAssertEqual(key.publicKey.x963Representation.base64EncodedString(), Fixtures.ecdsaX963Base64)
    }

    func testUnsupportedAndBrokenKeys() {
        XCTAssertThrowsError(try PrivateKeyParser.parse("hello")) { error in
            guard case KeyParseError.unsupportedFormat = error else { return XCTFail("\(error)") }
        }
        XCTAssertThrowsError(try PrivateKeyParser.parse("PuTTY-User-Key-File-3: ssh-ed25519\n")) { error in
            guard case KeyParseError.unsupportedFormat = error else { return XCTFail("\(error)") }
        }
        XCTAssertThrowsError(try PrivateKeyParser.parse("ed25519-seed:AAAA")) { error in
            XCTAssertEqual(error as? KeyParseError, .malformed)
        }
        // Truncated OpenSSH key.
        let truncated = String(Fixtures.ed25519Body.prefix(80))
        XCTAssertThrowsError(try PrivateKeyParser.parse(Fixtures.pem("OPENSSH PRIVATE KEY", truncated)))
        // Legacy encrypted PEM.
        let legacy = Fixtures.pem("RSA PRIVATE KEY", "Proc-Type: 4,ENCRYPTED\nDEK-Info: AES-128-CBC,00000000000000000000000000000000\n\n" + Fixtures.rsaPKCS1Body)
        XCTAssertThrowsError(try PrivateKeyParser.parse(legacy)) { error in
            XCTAssertEqual(error as? KeyParseError, .encrypted)
        }
    }

    func testEncryptedOpenSSHKeyIsReported() throws {
        // Header of a passphrase-protected key (aes256-ctr + bcrypt); the private part is never decrypted.
        var writer = SSHWriter()
        writer.writeString("aes256-ctr")
        writer.writeString("bcrypt")
        writer.writeString([UInt8](repeating: 7, count: 24))
        writer.writeUInt32(1)
        writer.writeString(Ed25519Keys.publicBlob(Curve25519.Signing.PrivateKey().publicKey))
        writer.writeString([UInt8](repeating: 0x42, count: 144))
        let body = (Data("openssh-key-v1".utf8) + Data([0]) + writer.data).base64EncodedString(options: .lineLength64Characters)
        XCTAssertThrowsError(try PrivateKeyParser.parse(Fixtures.pem("OPENSSH PRIVATE KEY", body))) { error in
            XCTAssertEqual(error as? KeyParseError, .encrypted)
        }
        // Through the auth layer the message is user-facing and mentions the passphrase.
        XCTAssertThrowsError(try SSHUserAuth.offer(for: .key(privateKey: Fixtures.pem("OPENSSH PRIVATE KEY", body), passphrase: "x"))) { error in
            let transferError = error as? TransferError
            XCTAssertEqual(transferError?.code, .authFailed)
            XCTAssertTrue(transferError?.message.contains("Passphrase") ?? false)
        }
    }

    func testBigMath() {
        XCTAssertEqual(BigMath.mod([0x01, 0x00], [0x07]), [0x04]) // 256 mod 7 = 4
        XCTAssertEqual(BigMath.mod([0xFF, 0xFF, 0xFF], [0x01, 0x00, 0x01]), [0xFF, 0x00]) // 16777215 mod 65537 = 65280
        XCTAssertEqual(BigMath.mod([0x05], [0x09]), [0x05])
        XCTAssertEqual(BigMath.mod([0x09], [0x09]), [])
        XCTAssertEqual(BigMath.decrement([0x01, 0x00]), [0xFF])
        XCTAssertEqual(BigMath.decrement([0x00, 0x05]), [0x04])
        XCTAssertNil(BigMath.decrement([0x00]))
    }

    func testDEREncoding() {
        XCTAssertEqual(DER.integer([0]), [0x02, 0x01, 0x00])
        XCTAssertEqual(DER.integer([0x80]), [0x02, 0x02, 0x00, 0x80])
        XCTAssertEqual(DER.integer([0x00, 0x7F]), [0x02, 0x01, 0x7F])
        XCTAssertEqual(DER.length(0x7F), [0x7F])
        XCTAssertEqual(DER.length(0x80), [0x81, 0x80])
        XCTAssertEqual(DER.length(0x1234), [0x82, 0x12, 0x34])
    }
}
