// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "IndicatorCacheBuilder",
    platforms: [.macOS(.v13)],
    targets: [
        .executableTarget(
            name: "IndicatorCacheBuilder",
            path: "Sources/IndicatorCacheBuilder",
            linkerSettings: [.linkedLibrary("sqlite3")]
        )
    ]
)
