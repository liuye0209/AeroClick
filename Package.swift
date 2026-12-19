// swift-tools-version: 6.0
import Foundation
import PackageDescription

let cltTestingPluginPath = "/Library/Developer/CommandLineTools/usr/lib/swift/host/plugins/testing"
let testSwiftSettings: [SwiftSetting] = FileManager.default.fileExists(atPath: cltTestingPluginPath)
    ? [.unsafeFlags(["-plugin-path", cltTestingPluginPath])]
    : []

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
            path: "Tests/AeroClickTests",
            swiftSettings: testSwiftSettings
        ),
    ]
)
