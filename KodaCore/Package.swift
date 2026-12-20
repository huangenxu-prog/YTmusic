// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "KodaCore",
    platforms: [.iOS(.v26), .macOS(.v26)],
    products: [
        .library(name: "KodaCore", targets: ["KodaCore"]),
    ],
    dependencies: [.package(path: "../Vendor/YTMKit")],
    targets: [
        .target(name: "KodaCore", dependencies: [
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
