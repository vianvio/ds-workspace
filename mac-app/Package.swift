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
        .target(
            name: "DSWorkspaceVirtualDisplay",
            path: "Sources/DSWorkspaceVirtualDisplay",
            publicHeadersPath: "include",
            linkerSettings: [
                .linkedFramework("CoreGraphics"),
                .linkedFramework("Foundation"),
            ]
        ),
        .executableTarget(
            name: "DSWorkspaceApp",
            dependencies: ["DSWorkspaceCore", "DSWorkspaceVirtualDisplay"],
            path: "Sources/DSWorkspaceApp",
            linkerSettings: [
                .linkedFramework("ScreenCaptureKit"),
                .linkedFramework("VideoToolbox"),
                .linkedFramework("CoreMedia"),
                .linkedFramework("CoreVideo"),
                .linkedFramework("CoreAudio"),
                .linkedFramework("AudioToolbox"),
                .linkedFramework("Vision"),
                .linkedFramework("ImageIO"),
            ]
        ),
        .testTarget(
            name: "DSWorkspaceCoreTests",
            dependencies: ["DSWorkspaceCore"],
            path: "Tests/DSWorkspaceCoreTests"
        ),
    ]
)
