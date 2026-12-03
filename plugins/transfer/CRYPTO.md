# Cryptography in the CodeviaTransfer plugin

Why this file exists: the app declares `ITSAppUsesNonExemptEncryption = NO` in Info.plist. That is only
straightforward if every piece of encryption the app performs comes from Apple's operating system, and
the app does not ship its own crypto library. This file lists what the Publish feature does, which code
performs it, and how CI makes sure no third-party crypto code gets into the binary.

## Summary

* **All encryption, hashing, key agreement and signing comes from Apple frameworks**: CryptoKit,
  Security.framework, and the TLS stack behind URLSession.
* **The app binary contains no bundled crypto implementation.** The `ios-build` job in
  `.github/workflows/ci.yml` checks the linked Release binary and **fails** if it finds symbols of BoringSSL
  / swift-crypto extras, OpenSSL, libsodium, CryptoSwift, or bcrypt / Blowfish.
* SFTP is the plugin's own small SFTP client (`SFTPWire.swift`, `SSHTransport.swift`, `SFTPSession.swift`)
  on swift-nio-ssh. An earlier version used the Citadel library. Citadel depends on swift-crypto's
  `_CryptoExtras`, which links BoringSSL on iOS too, and brings its own C bcrypt/Blowfish. In that build
  the app binary contained 3,586 `CCryptoBoringSSL_*` symbols and 9 bcrypt/Blowfish symbols, all unused.
  Citadel was therefore replaced.

## What each protocol uses

| Feature | Encryption | Implemented by |
|---|---|---|
| `http` (Netlify, Vercel, Neocities, cPanel APIs) | HTTPS / TLS | URLSession (OS) |
| FTPS explicit and implicit, control and data connections | TLS | `URLSessionStreamTask.startSecureConnection()` (OS) |
| FTPS certificate check | X.509 trust evaluation, SHA-256 fingerprint | Security.framework `SecTrustEvaluateWithError`, CryptoKit `SHA256` |
| FTP (plain) | none | - |
| SFTP key exchange | curve25519-sha256, ecdh-sha2-nistp256/384/521 | swift-nio-ssh → `Crypto` → **CryptoKit** |
| SFTP transport encryption | aes128-gcm@openssh.com, aes256-gcm@openssh.com | swift-nio-ssh → CryptoKit `AES.GCM` |
| SFTP host key verification | ssh-ed25519, ecdsa-sha2-nistp256/384/521 signatures | swift-nio-ssh → CryptoKit |
| SFTP user auth: Ed25519 / ECDSA keys | signatures | CryptoKit (via swift-nio-ssh) |
| SFTP user auth: RSA keys | rsa-sha2-256 signatures | **Security.framework** `SecKeyCreateSignature` (plugin code, `SSHAuth.swift`) |
| Host key fingerprints | SHA-256 | CryptoKit |
| `generateKey` | Ed25519 key generation | CryptoKit `Curve25519.Signing.PrivateKey()` |
| Random numbers in SSH | CSPRNG | `SystemRandomNumberGenerator` (OS) |

## Dependencies

| Package | Products used | Crypto inside |
|---|---|---|
| `Joannis/swift-nio-ssh` 0.3.5 (fork of apple/swift-nio-ssh that adds custom key types, needed for RSA keys signed by Security.framework) | `NIOSSH` | None of its own. It depends on swift-crypto's `Crypto`, swift-nio and swift-atomics only. Built-in algorithms: AES-GCM, curve25519 / ECDH P-256/384/521, Ed25519 / ECDSA, all through `Crypto`. |
| `apple/swift-crypto` 3.x (transitive) | `Crypto` only | On Apple platforms `Crypto` re-exports CryptoKit (`@_exported import CryptoKit`). Its BoringSSL backend is a dependency of `Crypto` only `.when(platforms: nonDarwinPlatforms)`, so it is not compiled for iOS. The products `_CryptoExtras` / `CryptoExtras` would link BoringSSL on every platform; nothing in this project uses them (`core/Package.swift` says so in a comment). |
| `apple/swift-nio`, `apple/swift-atomics`, `apple/swift-collections`, `apple/swift-system` (transitive) | networking, atomics | none |

The plugin does not register any extra algorithms with swift-nio-ssh (`NIOSSHAlgorithms.register` is never
called), so only the built-in set above is offered to servers.

Passphrase-protected private keys are refused with a clear message. Decrypting them would need bcrypt-pbkdf
(Blowfish), which Apple's frameworks do not provide.

## Evidence

The `ios-build` job of `.github/workflows/ci.yml` builds the whole app (Release, iOS, arm64). Its step
"Check that no bundled cryptography is linked" runs `nm -U` on `App.app/App`. It fails the build if any
defined symbol matches
`CCryptoBoringSSL|CryptoBoringWrapper|CryptoExtras|bcrypt|Blowfish|blf_|_EVP_|_SSL_CTX_|_OPENSSL_|_AES_(en|de)crypt|_AES_set_|sodium_|_crypto_(box|sign|secretbox|aead)|CryptoSwift`.
It also lists the crypto frameworks linked: `CryptoKit.framework` and `Security.framework`.

## Consequences of the algorithm set

Servers must offer AES-GCM and an Ed25519 or ECDSA host key. Every OpenSSH release of the last decade
does (AES-GCM since OpenSSH 6.2 and Ed25519 since 6.5, both from 2013-2014). The public test server
test.rebex.net works too. Servers that only offer AES-CTR or only an RSA host key fail with
`PROTOCOL_ERROR` and a message saying so.

RSA user keys are sent with the `rsa-sha2-256` algorithm (RFC 8332). swift-nio-ssh writes the same name
in the key blob, which OpenSSH accepts; some non-OpenSSH servers may not. Ed25519 keys (the ones
`generateKey` creates) work everywhere.
