// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Relay", defaultLocalization: "en", platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(
            name: "Relay",
            resources: [
                .process("Resources"), .copy("../../README.md"), .copy("../../README.zh-CN.md"),
                .copy("../../images"), .copy("../../LICENSE"), .copy("../../SECURITY.md"),
            ]),
        .testTarget(name: "RelayTests", dependencies: ["Relay"]),
    ])
