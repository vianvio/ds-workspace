// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "DSWorkspace",
    platforms: [
        .macOS(.v13)
    ],
    products: [
        .library(name: "DSWorkspaceCore", targets: ["DSWorkspaceCore"]),
        .executable(name: "DSWorkspaceApp", targets: ["DSWorkspaceApp"]),
    ],
    targets: [
        .target(
            name: "DSWorkspaceCore",
            path: "Sources/DSWorkspaceCore"
        ),
        .executableTarget(
            name: "DSWorkspaceApp",
            dependencies: ["DSWorkspaceCore"],
            path: "Sources/DSWorkspaceApp"
        ),
        .testTarget(
            name: "DSWorkspaceCoreTests",
            dependencies: ["DSWorkspaceCore"],
            path: "Tests/DSWorkspaceCoreTests"
        ),
    ]
)
