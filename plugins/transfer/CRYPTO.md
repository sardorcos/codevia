# Cryptography in the CodeviaTransfer plugin

Why this file exists: the app declares `ITSAppUsesNonExemptEncryption = NO` in Info.plist. That is only
straightforward if every piece of encryption the app performs comes from Apple's operating system. This
file lists what the Publish feature does, which code performs it, and what third-party crypto code is
linked into the binary without being used, so the owner can answer App Store Connect's export compliance
questions with the facts in hand.

## Summary

* **At runtime, all encryption, hashing, key agreement and signing comes from Apple frameworks**:
  CryptoKit, Security.framework, and the TLS stack behind URLSession.
* **But Citadel (the SFTP library) links two third-party crypto implementations into the app**:
  BoringSSL (via swift-crypto's `_CryptoExtras`) and a small C bcrypt/Blowfish. The plugin never calls
  them: it does not enable the Citadel algorithms that use them, and it implements RSA itself on
  Security.framework. The code is still in the binary (see "Evidence" below).
* If the owner wants the binary itself to contain no non-Apple crypto, the fix is to replace Citadel by a
  small SFTP client written on swift-nio-ssh (see "Option: drop Citadel"). Nothing else in the plugin
  would have to change.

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

swift-crypto's `Crypto` module re-exports CryptoKit on Apple platforms and does not build its BoringSSL
backend there (`Package.swift`: `CCryptoBoringSSL` is a dependency of `Crypto` only
`.when(platforms: nonDarwinPlatforms)`). swift-nio-ssh (the Joannis fork 0.3.x used by Citadel 0.11.1)
depends only on `Crypto`, swift-nio and swift-atomics.

The plugin creates Citadel's SSH client with `SSHAlgorithms()` (Citadel's default, which adds nothing),
so only swift-nio-ssh's built-in algorithms above are offered to the server. Citadel's extra algorithms
are registered with swift-nio-ssh only when `SSHAlgorithms.all` or custom additions are passed, which this
plugin never does.

## Third-party crypto code that is linked but not used

| Code | Comes from | What Citadel uses it for | Used by this plugin? |
|---|---|---|---|
| **BoringSSL** (`CCryptoBoringSSL`, C; AES, RSA, SHA-1, bignum, …) | swift-crypto `_CryptoExtras` / `CryptoExtras`, which depend on it on **all** platforms including iOS; Citadel also imports it directly | `Insecure.RSA` (ssh-rsa keys and SHA-1 signatures), `AES128CTR` transport, `diffie-hellman-group14-sha1/sha256` key exchange, RSA key parsing | **No.** RSA keys go through Security.framework; AES-CTR and DH group 14 are never enabled. |
| **bcrypt_pbkdf + Blowfish** (`CCitadelBcrypt`, C) | Citadel | Decrypting passphrase-protected OpenSSH private keys | **No.** Passphrase-protected keys are refused with a clear message instead of being decrypted. |
| BigInt (Swift, arbitrary-precision arithmetic) | Citadel dependency | RSA helpers | No (and it is arithmetic, not encryption). The plugin's own RSA code only needs `d mod (p-1)` / `d mod (q-1)`, computed with a few lines of plain arithmetic in `SSHKeys.swift`. |

### Evidence

The `ios-build` job of `.github/workflows/ci.yml` builds the whole app (Release, iOS) and its step
"Report linked cryptography (informational)" prints how many BoringSSL and bcrypt symbols are present in
the final, linked app binary after dead-code stripping. Result of the first run on `release/1.3-transfer`
(Xcode 26, Release, arm64):

* `CCryptoBoringSSL_*` defined symbols in `App.app/App`: **3586**, including
  `CCryptoBoringSSL_AES_encrypt`, `_AES_ctr128_encrypt`, `_AES_cbc_encrypt`, `_BCM_aes_encrypt`, … The
  linker keeps them because Citadel's Swift types that reference them (RSA, AES-CTR, DH group 14) are
  reachable through protocol-conformance metadata, even though the plugin never instantiates them.
* Citadel bcrypt / Blowfish: **9** symbols (`citadel_bcrypt_pbkdf`, `citadel_Blowfish_*`, `citadel_blf_enc`).
* System frameworks linked: `CryptoKit.framework`, `Security.framework`.

So the honest description is: *the app performs encryption only through Apple's frameworks, but its
binary also contains an unused copy of BoringSSL and a small unused Blowfish/bcrypt implementation that
come with the Citadel SSH library.*

## Consequences of the restricted algorithm set

Servers must offer AES-GCM and an Ed25519 or ECDSA host key. Every OpenSSH release of the last decade
does (OpenSSH has offered AES-GCM since 6.2 and Ed25519 since 6.5, both from 2013-2014). Servers that only
offer AES-CTR or only an RSA host key fail with `PROTOCOL_ERROR` and a message saying so.

RSA user keys are sent with the `rsa-sha2-256` algorithm (RFC 8332). swift-nio-ssh writes the same name
in the key blob, which OpenSSH accepts; some non-OpenSSH servers may not. Ed25519 keys (the ones
`generateKey` creates) work everywhere.

## Option: drop Citadel

To remove BoringSSL and bcrypt from the binary entirely, replace Citadel with an SFTP v3 client written
directly on swift-nio-ssh (open/write/close, mkdir, stat, opendir/readdir, remove, realpath: roughly 500
to 700 lines), and depend on swift-nio-ssh directly. `SFTPSession.swift` is the only file that uses
Citadel; the rest of the plugin (keys, RSA signing, host key checks, FTP/FTPS, HTTP) already avoids it.
