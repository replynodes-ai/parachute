// swift-tools-version:5.10
import PackageDescription

let package = Package(
    name: "ParachuteCore",
    platforms: [
        .macOS("13.0"),
        .iOS("18.0"),
    ],
    products: [
        .library(name: "ParachuteProtocol", targets: ["ParachuteProtocol"]),
        .library(name: "ParachuteKit", targets: ["ParachuteKit"]),
        .library(name: "ParachuteHost", targets: ["ParachuteHost"]),
        .executable(name: "parachute-probe", targets: ["parachute-probe"]),
    ],
    dependencies: [
        .package(url: "https://github.com/apple/swift-crypto.git", from: "3.0.0"),
        .package(url: "https://github.com/apple/swift-certificates.git", from: "1.5.0"),
        .package(url: "https://github.com/apple/swift-asn1.git", from: "1.1.0"),
    ],
    targets: [
        // Pure Swift: wire format, messages, pairing link and proof. No Apple-only APIs.
        .target(
            name: "ParachuteProtocol",
            dependencies: [.product(name: "Crypto", package: "swift-crypto")]
        ),
        // Shared by the Mac host and the iPhone app: TLS identity, QUIC setup, framed streams.
        .target(
            name: "ParachuteKit",
            dependencies: [
                "ParachuteProtocol",
                .product(name: "Crypto", package: "swift-crypto"),
                .product(name: "X509", package: "swift-certificates"),
                .product(name: "SwiftASN1", package: "swift-asn1"),
            ]
        ),
        // macOS only: capture, encode, input injection, server, Away mode.
        .target(
            name: "ParachuteHost",
            dependencies: ["ParachuteKit", "ParachuteProtocol"],
            // The phone web app's page, served by WebServer.
            resources: [.copy("Resources/Web")]
        ),
        // macOS command-line test client used until the iPhone app exists.
        .executableTarget(
            name: "parachute-probe",
            dependencies: ["ParachuteKit", "ParachuteProtocol"]
        ),
        .testTarget(
            name: "ParachuteProtocolTests",
            dependencies: ["ParachuteProtocol"]
        ),
        // Uses the real Keychain, so it runs on macOS only.
        .testTarget(
            name: "ParachuteKitTests",
            dependencies: ["ParachuteKit"]
        ),
    ]
)
