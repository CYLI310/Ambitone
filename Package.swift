// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "OpenEQ",
    platforms: [.macOS("26.0")],
    products: [
        .executable(name: "OpenEQ", targets: ["OpenEQ"]),
    ],
    targets: [
        // Real-time DSP engine + Core Audio IOProc, written in C11 (64-bit float processing, lock-free).
        .target(
            name: "OpenEQCore",
            path: "Sources/OpenEQCore",
            cSettings: [
                .unsafeFlags(["-O3", "-ffp-contract=off"]),
            ]
        ),
        // Models, filter math helpers, Core Audio device / tap management (no UI).
        .target(
            name: "OpenEQKit",
            dependencies: ["OpenEQCore"],
            path: "Sources/OpenEQKit"
        ),
        // SwiftUI app.
        .executableTarget(
            name: "OpenEQ",
            dependencies: ["OpenEQKit", "OpenEQCore"],
            path: "Sources/OpenEQ"
        ),
        .testTarget(
            name: "OpenEQTests",
            dependencies: ["OpenEQCore", "OpenEQKit"],
            path: "Tests/OpenEQTests"
        ),
    ]
)
