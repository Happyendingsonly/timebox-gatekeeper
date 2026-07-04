// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "TimeBoxGatekeeper",
    platforms: [.macOS(.v13)],
    targets: [
        .executableTarget(
            name: "Gatekeeper",
            path: "Sources/Gatekeeper"
        )
    ]
)
