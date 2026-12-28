// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "footprint-swift",
    platforms: [.iOS(.v16), .macOS(.v13)],
    products: [
        .library(name: "Footprint", targets: ["Footprint"]),
        .executable(name: "footprint-chart", targets: ["ChartRunner"])
    ],
    targets: [
        .target(name: "Footprint"),
        .target(name: "ChartAdapter", dependencies: ["Footprint"]),
        .executableTarget(name: "ChartRunner", dependencies: ["ChartAdapter", "Footprint"]),
        .testTarget(
            name: "FootprintTests",
            dependencies: ["Footprint", "ChartAdapter"],
            resources: [.copy("cases")]
        )
    ]
)
