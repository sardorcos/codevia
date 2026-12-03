import CryptoKit
import Foundation
import NIOCore
import NIOSSH
import Security

/// Builds the swift-nio-ssh user authentication offer for the user's credentials.
enum SSHUserAuth {
    static func offer(for auth: TransferAuth) throws -> NIOSSHUserAuthenticationOffer.Offer {
        switch auth {
        case .password(let password):
            return .password(.init(password: password))
        case .key(let text, _):
            // A passphrase is accepted by the contract but only unencrypted keys are supported;
            // an encrypted key is reported as such by the parser.
            let key: SSHPrivateKey
            do {
                key = try PrivateKeyParser.parse(text)
            } catch let error as KeyParseError {
                throw TransferError(.authFailed, error.userMessage)
            }
            return .privateKey(.init(privateKey: try nioKey(for: key)))
        }
    }

    static func nioKey(for key: SSHPrivateKey) throws -> NIOSSHPrivateKey {
        switch key {
        case .ed25519(let key): return NIOSSHPrivateKey(ed25519Key: key)
        case .p256(let key): return NIOSSHPrivateKey(p256Key: key)
        case .p384(let key): return NIOSSHPrivateKey(p384Key: key)
        case .p521(let key): return NIOSSHPrivateKey(p521Key: key)
        case .rsa(let components):
            do {
                return NIOSSHPrivateKey(custom: try RSASHA256PrivateKey(components: components))
            } catch {
                throw TransferError(.authFailed, KeyParseError.malformed.userMessage)
            }
        }
    }
}

/// Offers the user's single credential once. A second request means the server rejected it.
final class SingleOfferAuthDelegate: NIOSSHClientUserAuthenticationDelegate {
    private let username: String
    private let offer: NIOSSHUserAuthenticationOffer.Offer
    private let lock = NSLock()
    private var offered = false

    init(username: String, offer: NIOSSHUserAuthenticationOffer.Offer) {
        self.username = username
        self.offer = offer
    }

    func nextAuthenticationType(
        availableMethods: NIOSSHAvailableUserAuthenticationMethods,
        nextChallengePromise: EventLoopPromise<NIOSSHUserAuthenticationOffer?>
    ) {
        let alreadyOffered: Bool = lock.sync {
            let previous = offered
            offered = true
            return previous
        }
        if alreadyOffered {
            nextChallengePromise.fail(TransferError(.authFailed, "The server rejected the user name or credentials."))
            return
        }
        switch offer {
        case .password where !availableMethods.contains(.password):
            nextChallengePromise.fail(TransferError(.authFailed, "The server does not accept password sign-in for this account. Use an SSH key."))
            return
        case .privateKey where !availableMethods.contains(.publicKey):
            nextChallengePromise.fail(TransferError(.authFailed, "The server does not accept SSH key sign-in for this account. Use a password."))
            return
        default:
            break
        }
        nextChallengePromise.succeed(NIOSSHUserAuthenticationOffer(username: username, serviceName: "", offer: offer))
    }
}

// MARK: - RSA user keys (RFC 8332, rsa-sha2-256) signed with Security.framework

enum RSAKeyError: Error {
    case importFailed
    case signingFailed
    case notReadable
}

/// RSA public key as presented to the server for rsa-sha2-256 authentication.
///
/// swift-nio-ssh writes the same name as the user-auth algorithm and as the type inside the key blob.
/// RFC 8332 wants "rsa-sha2-256" for the former and "ssh-rsa" for the latter; OpenSSH accepts
/// "rsa-sha2-256" in both places (it maps the name to its RSA key type), which is what makes this work.
/// Other server implementations may reject it; Ed25519 keys are the recommended choice.
struct RSASHA256PublicKey: NIOSSHPublicKeyProtocol {
    static let publicKeyPrefix = "rsa-sha2-256"

    let modulus: [UInt8]
    let exponent: [UInt8]

    var rawRepresentation: Data {
        var writer = SSHWriter()
        writer.writeMPInt(exponent)
        writer.writeMPInt(modulus)
        return writer.data
    }

    func isValidSignature<D: DataProtocol>(_ signature: NIOSSHSignatureProtocol, for data: D) -> Bool {
        guard let signature = signature as? RSASHA256Signature else { return false }
        let components = Data(DER.sequence(DER.integer(modulus) + DER.integer(exponent)))
        let attributes: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeRSA,
            kSecAttrKeyClass as String: kSecAttrKeyClassPublic
        ]
        guard let key = SecKeyCreateWithData(components as CFData, attributes as CFDictionary, nil) else { return false }
        return SecKeyVerifySignature(key, .rsaSignatureMessagePKCS1v15SHA256, Data(data) as CFData,
                                     signature.rawRepresentation as CFData, nil)
    }

    func write(to buffer: inout ByteBuffer) -> Int {
        buffer.writeBytes(rawRepresentation)
    }

    static func read(from buffer: inout ByteBuffer) throws -> RSASHA256PublicKey {
        // Never registered with swift-nio-ssh, so it never has to parse one.
        throw RSAKeyError.notReadable
    }
}

struct RSASHA256Signature: NIOSSHSignatureProtocol {
    static let signaturePrefix = "rsa-sha2-256"

    let rawRepresentation: Data

    func write(to buffer: inout ByteBuffer) -> Int {
        // swift-nio-ssh has already written the "rsa-sha2-256" name; the signature follows as an SSH string.
        var written = buffer.writeInteger(UInt32(rawRepresentation.count))
        written += buffer.writeBytes(rawRepresentation)
        return written
    }

    static func read(from buffer: inout ByteBuffer) throws -> RSASHA256Signature {
        guard let length = buffer.readInteger(as: UInt32.self), let bytes = buffer.readBytes(length: Int(length)) else {
            throw RSAKeyError.notReadable
        }
        return RSASHA256Signature(rawRepresentation: Data(bytes))
    }
}

final class RSASHA256PrivateKey: NIOSSHPrivateKeyProtocol {
    static let keyPrefix = "rsa-sha2-256"

    private let secKey: SecKey
    private let rsaPublicKey: RSASHA256PublicKey

    var publicKey: NIOSSHPublicKeyProtocol { rsaPublicKey }

    init(components: RSAKeyComponents) throws {
        let attributes: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeRSA,
            kSecAttrKeyClass as String: kSecAttrKeyClassPrivate
        ]
        let der = try components.pkcs1PrivateKeyDER()
        guard let key = SecKeyCreateWithData(der as CFData, attributes as CFDictionary, nil) else {
            throw RSAKeyError.importFailed
        }
        secKey = key
        rsaPublicKey = RSASHA256PublicKey(modulus: components.modulus, exponent: components.publicExponent)
    }

    func signature<D: DataProtocol>(for data: D) throws -> NIOSSHSignatureProtocol {
        guard let signature = SecKeyCreateSignature(secKey, .rsaSignatureMessagePKCS1v15SHA256, Data(data) as CFData, nil) else {
            throw RSAKeyError.signingFailed
        }
        return RSASHA256Signature(rawRepresentation: signature as Data)
    }
}
