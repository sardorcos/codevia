// swift-tools-version: 5.9
import PackageDescription

// Capacitor plugin package for the iOS app. `npx cap sync ios` adds it to ios/App/CapApp-SPM/Package.swift
// as "CodeviaTransfer" (the npm package is codevia-transfer). The protocol code lives in ./core, which has
// no Capacitor dependency and is tested on macOS with `swift test --package-path plugins/transfer/core`.
let package = Package(
    name: "CodeviaTransfer",
    platforms: [.iOS(.v16)],
    products: [
        .library(
            name: "CodeviaTransfer",
            targets: ["CodeviaTransferPlugin"])
    ],
    dependencies: [
        .package(url: "https://github.com/ionic-team/capacitor-swift-pm.git", from: "8.0.0"),
        .package(path: "core")
    ],
    targets: [
        .target(
            name: "CodeviaTransferPlugin",
            dependencies: [
                .product(name: "Capacitor", package: "capacitor-swift-pm"),
                .product(name: "Cordova", package: "capacitor-swift-pm"),
                .product(name: "TransferCore", package: "core")
            ],
            path: "ios/Sources/CodeviaTransferPlugin")
    ]
)
