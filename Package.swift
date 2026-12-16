// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "AeroClick",
    platforms: [
        .macOS("14.2"),
    ],
    products: [
        .executable(name: "AeroClick", targets: ["AeroClick"]),
    ],
    targets: [
        .executableTarget(
            name: "AeroClick",
            path: "Sources/AeroClick"
        ),
        .testTarget(
            name: "AeroClickTests",
            dependencies: ["AeroClick"],
            path: "Tests/AeroClickTests"
        ),
    ]
)
