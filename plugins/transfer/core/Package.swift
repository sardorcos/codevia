// swift-tools-version: 5.9
import PackageDescription

// Protocol logic of the CodeviaTransfer plugin (SFTP, FTP, FTPS, HTTPS), without any Capacitor code,
// so it builds and tests on macOS with `swift test` as well as inside the iOS app.
//
// Citadel is pinned to 0.11.1: later releases raise the minimum to iOS 17, and the app supports iOS 16.4.
// See ../CRYPTO.md for which cryptography these dependencies bring in and which of it is actually used.
let package = Package(
    name: "CodeviaTransferCore",
    platforms: [.iOS(.v16), .macOS(.v13)],
    products: [
        .library(name: "TransferCore", targets: ["TransferCore"])
    ],
    dependencies: [
        .package(url: "https://github.com/orlandos-nl/Citadel.git", exact: "0.11.1"),
        // The swift-nio-ssh fork Citadel 0.11.1 is built on (adds custom key types to apple/swift-nio-ssh).
        .package(url: "https://github.com/Joannis/swift-nio-ssh.git", "0.3.4" ..< "0.4.0"),
        .package(url: "https://github.com/apple/swift-nio.git", from: "2.81.0")
    ],
    targets: [
        .target(
            name: "TransferCore",
            dependencies: [
                .product(name: "Citadel", package: "Citadel"),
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
