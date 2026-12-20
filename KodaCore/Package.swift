// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "KodaCore",
    platforms: [.iOS(.v26), .macOS(.v26)],
    products: [
        .library(name: "KodaCore", targets: ["KodaCore"]),
    ],
    dependencies: [
        .package(path: "../Vendor/YTMKit"),
        .package(url: "https://github.com/alexeichhorn/YouTubeKit.git", exact: "0.4.12"),
    ],
    targets: [
        .target(name: "KodaCore", dependencies: [
            .product(name: "YouTubeKit", package: "YouTubeKit"),
            .product(name: "YTMCore", package: "YTMKit"),
            .product(name: "YTMAudio", package: "YTMKit"),
            .product(name: "YTMPlayback", package: "YTMKit"),
        ]),
        .testTarget(
            name: "KodaCoreTests",
            dependencies: ["KodaCore"],
            resources: [.copy("Fixtures")]
        ),
    ]
)
