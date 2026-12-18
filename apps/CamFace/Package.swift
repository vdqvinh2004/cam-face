// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "CamFace",
    defaultLocalization: "en",
    platforms: [.macOS(.v15)],
    dependencies: [.package(url: "https://github.com/vdqvinh2004/cam-kit", exact: "0.10.0")],
    targets: [
        .executableTarget(
            name: "CamFace",
            dependencies: [.product(name: "CamKit", package: "cam-kit")],
            path: "source",
            resources: [.process("Resources")],
            swiftSettings: [.unsafeFlags(["-warnings-as-errors"])]
        ),
    ]
)
