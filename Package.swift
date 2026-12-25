// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "AnyPods",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "AnyPodsCore", targets: ["AnyPodsCore"]),
        .executable(name: "AnyPods", targets: ["AnyPodsMac"]),
        .executable(name: "anypods-sdpdump", targets: ["AnyPodsSDPDump"]),
        .executable(name: "anypods-nearbyprobe", targets: ["AnyPodsNearbyProbe"])
    ],
    targets: [
        .target(
            name: "AnyPodsCore",
            resources: [.process("Resources")]
        ),
        // ponytail: Swift 5 mode for the app target only; IOBluetooth delegates are not Sendable. Core stays Swift 6.
        .executableTarget(name: "AnyPodsMac", dependencies: ["AnyPodsCore"],
                          swiftSettings: [.swiftLanguageMode(.v5)]),
        // ponytail: dev tool, Swift 5 mode to skip actor-isolation ceremony around IOBluetooth delegates
        .executableTarget(name: "AnyPodsSDPDump", dependencies: ["AnyPodsCore"],
                          swiftSettings: [.swiftLanguageMode(.v5)]),
        .executableTarget(name: "AnyPodsNearbyProbe", swiftSettings: [.swiftLanguageMode(.v5)]),
        .testTarget(name: "AnyPodsCoreTests", dependencies: ["AnyPodsCore"])
    ]
)
