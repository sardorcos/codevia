// swift-tools-version: 5.9
import PackageDescription

// Protocol logic of the CodeviaTransfer plugin (SFTP, FTP, FTPS, HTTPS), without any Capacitor code,
// so it builds and tests on macOS with `swift test` as well as inside the iOS app.
//
// Dependencies are chosen so that the app contains no cryptography other than Apple's (see ../CRYPTO.md):
// swift-nio-ssh depends only on swift-crypto's `Crypto` product, which on Apple platforms is CryptoKit.
// Never add swift-crypto's `_CryptoExtras` / `CryptoExtras` (they link BoringSSL on every platform).
let package = Package(
    name: "CodeviaTransferCore",
    platforms: [.iOS(.v16), .macOS(.v13)],
    products: [
        .library(name: "TransferCore", targets: ["TransferCore"])
    ],
    dependencies: [
        // Fork of apple/swift-nio-ssh that adds custom key types (needed for RSA user keys signed with
        // Security.framework). Pinned: tested version.
        .package(url: "https://github.com/Joannis/swift-nio-ssh.git", exact: "0.3.5"),
        .package(url: "https://github.com/apple/swift-nio.git", from: "2.81.0")
    ],
    targets: [
        .target(
            name: "TransferCore",
            dependencies: [
                .product(name: "NIOSSH", package: "swift-nio-ssh"),
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOPosix", package: "swift-nio")
            ]
        ),
        .testTarget(
            name: "TransferCoreTests",
            dependencies: ["TransferCore"]
        )
    ]
)
