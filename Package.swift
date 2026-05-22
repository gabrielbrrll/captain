// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "Captain",
    platforms: [.macOS(.v13)],
    targets: [
        .executableTarget(
            name: "Captain",
            path: "Sources/Captain"
        )
    ]
)
