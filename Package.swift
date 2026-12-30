// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "fan",
    platforms: [.macOS(.v13)],
    targets: [
        .target(name: "CSMC", linkerSettings: [.linkedFramework("IOKit")]),
        .executableTarget(name: "fan", dependencies: ["CSMC"]),
        .testTarget(name: "fanTests", dependencies: ["fan"]),
    ]
)
