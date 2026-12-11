// swift-tools-version: 6.1
import PackageDescription

let package = Package(
    name: "codex-collab",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "collab-mcp", targets: ["collab-mcp"]),
        .executable(name: "CodexCollab", targets: ["CodexCollab"]),
    ],
    dependencies: [
        .package(url: "https://github.com/modelcontextprotocol/swift-sdk", from: "0.12.1"),
    ],
    targets: [
        .target(name: "CollabCore"),
        .testTarget(
            name: "CollabCoreTests",
            dependencies: ["CollabCore"]
        ),
        .target(
            name: "CollabMCP",
            dependencies: ["CollabCore", .product(name: "MCP", package: "swift-sdk")]
        ),
        .testTarget(
            name: "CollabMCPTests",
            dependencies: ["CollabMCP", "CollabCore", .product(name: "MCP", package: "swift-sdk")]
        ),
        .executableTarget(
            name: "collab-mcp",
            dependencies: ["CollabMCP", "CollabCore"]
        ),
        // 窓（CodexCollab.app の中身）。Info.plist は scripts/build-dist.sh が .app に組む。
        .executableTarget(
            name: "CodexCollab",
            dependencies: ["CollabCore"],
            exclude: ["Info.plist"]
        ),
    ]
)
