// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Hodor",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(name: "HodorCore", targets: ["HodorCore"]),
        .library(name: "HodorSystem", targets: ["HodorSystem"]),
        .executable(name: "hodor", targets: ["hodor"]),
        .executable(name: "HodorApp", targets: ["HodorApp"]),
    ],
    targets: [
        .target(
            name: "HodorCore",
            path: "Sources/HodorCore"
        ),
        .target(
            name: "HodorSystem",
            dependencies: ["HodorCore"],
            path: "Sources/HodorSystem",
            linkerSettings: [
                .linkedFramework("IOKit"),
                .linkedFramework("CoreFoundation"),
            ]
        ),
        .executableTarget(
            name: "hodor",
            dependencies: ["HodorCore", "HodorSystem"],
            path: "Sources/hodor"
        ),
        .executableTarget(
            name: "HodorApp",
            dependencies: ["HodorCore", "HodorSystem"],
            path: "Sources/HodorApp",
            linkerSettings: [
                .linkedFramework("SwiftUI"),
                .linkedFramework("AppKit"),
                .linkedFramework("ServiceManagement"),
            ]
        ),
        .testTarget(
            name: "HodorCoreTests",
            dependencies: ["HodorCore"],
            path: "Tests/HodorCoreTests"
        ),
        .testTarget(
            name: "HodorSystemTests",
            dependencies: ["HodorCore", "HodorSystem"],
            path: "Tests/HodorSystemTests"
        ),
        .testTarget(
            name: "HodorAppTests",
            dependencies: ["HodorCore", "HodorSystem", "HodorApp"],
            path: "Tests/HodorAppTests"
        ),
    ]
)
