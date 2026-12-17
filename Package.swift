// swift-tools-version: 5.10

import PackageDescription

let package = Package(
    name: "cryptomako-ios",
    platforms: [
        .iOS(.v17),
        .macOS(.v14), // so `swift test` can run library tests on the Mac host
    ],
    products: [
        .library(name: "CryptoMakoVault", targets: ["CryptoMakoVault"]),
        .library(name: "CryptoMakoS3", targets: ["CryptoMakoS3"]),
        .library(name: "CryptoMakoShared", targets: ["CryptoMakoShared"]),
    ],
    dependencies: [
        .package(url: "https://github.com/cryptomator/cryptolib-swift.git", .upToNextMinor(from: "1.1.0")),
    ],
    targets: [
        .target(name: "CryptoMakoLogging"),
        .target(name: "CryptoMakoS3", dependencies: ["CryptoMakoLogging"]),
        .target(name: "CryptoMakoShared", dependencies: ["CryptoMakoLogging"]),
        .target(
            name: "CryptoMakoVault",
            dependencies: [
                "CryptoMakoS3",
                "CryptoMakoShared",
                .product(name: "CryptomatorCryptoLib", package: "cryptolib-swift"),
            ]
        ),
        // The File Provider extension's sources, built as a library so swift test can
        // drive them on the Mac host. Not a product: the Xcode extension target still
        // compiles these files itself (project.yml).
        .target(
            name: "CryptoMakoFileProviderKit",
            dependencies: ["CryptoMakoVault", "CryptoMakoS3", "CryptoMakoShared"],
            path: "Sources/CryptoMakoFileProvider"
        ),
        .testTarget(
            name: "CryptoMakoFileProviderTests",
            dependencies: [
                "CryptoMakoFileProviderKit",
                "CryptoMakoVault",
                "CryptoMakoS3",
                "CryptoMakoShared",
            ]
        ),
        .testTarget(
            name: "CryptoMakoIntegrationTests",
            dependencies: [
                "CryptoMakoVault",
                "CryptoMakoS3",
                "CryptoMakoShared",
            ]
        ),
        .testTarget(
            name: "CryptoMakoVaultTests",
            dependencies: [
                "CryptoMakoVault",
                "CryptoMakoS3",
                "CryptoMakoShared",
            ]
        ),
    ]
)
