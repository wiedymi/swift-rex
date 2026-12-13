// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "swift-rex",
    platforms: [.macOS(.v13), .iOS(.v16)],
    products: [
        .executable(name: "rex-sessions", targets: ["ListSessions"]),
        .library(name: "RexCore", targets: ["RexCore"]),
        .library(name: "RexTransport", targets: ["RexTransport"]),
        .library(name: "RexClient", targets: ["RexClient"]),
        .library(name: "RexTerminal", targets: ["RexTerminal"]),
    ],
    targets: [
        .target(name: "RexCore"),
        .target(name: "RexTransport", dependencies: ["RexCore"]),
        .target(name: "RexClient", dependencies: ["RexCore", "RexTransport"]),
        .target(name: "RexTerminal", dependencies: ["RexCore", "RexTransport", "RexClient"]),
        .executableTarget(
            name: "ListSessions", dependencies: ["RexClient", "RexTransport"], path: "Examples/ListSessions"),
        .testTarget(name: "RexTests", dependencies: ["RexCore", "RexTransport", "RexClient", "RexTerminal"]),
    ]
)
