// swift-tools-version:6.4
import PackageDescription

let package = Package(
    name: "Sundial",
    platforms: [.macOS(.v27)],
    targets: [
        .executableTarget(
            name: "Sundial",
            path: "Sources/Sundial",
            linkerSettings: [.linkedLibrary("sqlite3")]
        ),
        .testTarget(name: "SundialTests", dependencies: ["Sundial"])
    ]
)
