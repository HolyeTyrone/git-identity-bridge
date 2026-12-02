// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "GitBridgeCore",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "GitBridgeCore", targets: ["GitBridgeCore"]),
        .library(name: "GitBridgeWorkflow", targets: ["GitBridgeWorkflow"]),
        .executable(name: "GitBridgeSSH", targets: ["GitBridgeSSH"]),
        .executable(name: "GitBridgeAskpass", targets: ["GitBridgeAskpass"]),
        .executable(name: "GitBridgeAcceptance", targets: ["GitBridgeAcceptance"])
    ],
    targets: [
        .systemLibrary(name: "CSQLite", pkgConfig: "sqlite3"),
        .target(name: "CProcessSupport"),
        .target(name: "GitBridgeCore", dependencies: ["CSQLite", "CProcessSupport"]),
        .target(name: "GitBridgeWorkflow", dependencies: ["GitBridgeCore"]),
        .executableTarget(name: "GitBridgeSSH", dependencies: ["CProcessSupport"]),
        .executableTarget(name: "GitBridgeAskpass"),
        .executableTarget(name: "GitBridgeAcceptance", dependencies: ["GitBridgeCore"]),
        .testTarget(name: "GitBridgeCoreTests", dependencies: ["GitBridgeCore", "GitBridgeWorkflow"])
    ]
)
