// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "QuotaIsle",
    platforms: [.macOS(.v13)],
    targets: [
        .executableTarget(
            name: "QuotaIsle",
            path: "Sources/QuotaIsle"
        )
    ]
)
