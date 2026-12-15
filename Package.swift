// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "VCAudioGuard",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "VCAGCore", targets: ["VCAGCore"]),
        .executable(name: "vcagctl", targets: ["vcagctl"]),
        .executable(name: "VCAudioGuard", targets: ["VCAudioGuard"]),
        .executable(name: "VCAGWatchdog", targets: ["VCAGWatchdog"]),
        .executable(name: "vcag-nmhost", targets: ["vcag-nmhost"]),
    ],
    targets: [
        .target(
            name: "VCAGCore",
            path: "Sources/VCAGCore",
            linkerSettings: [.linkedFramework("CoreAudio"), .linkedFramework("AudioToolbox")]
        ),
        .executableTarget(
            name: "vcagctl",
            dependencies: ["VCAGCore"],
            path: "Sources/vcagctl",
            linkerSettings: [.linkedFramework("AVFoundation")]
        ),
        .executableTarget(
            name: "VCAudioGuard",
            dependencies: ["VCAGCore"],
            path: "Sources/VCAudioGuard",
            linkerSettings: [.linkedFramework("Carbon"), .linkedFramework("ServiceManagement")]
        ),
        .executableTarget(name: "VCAGWatchdog", dependencies: ["VCAGCore"], path: "Sources/VCAGWatchdog"),
        .executableTarget(name: "vcag-nmhost", dependencies: ["VCAGCore"], path: "Sources/vcag-nmhost"),
        .testTarget(
            name: "VCAGCoreTests",
            dependencies: ["VCAGCore"],
            path: "Tests/VCAGCoreTests"
        ),
    ]
)
