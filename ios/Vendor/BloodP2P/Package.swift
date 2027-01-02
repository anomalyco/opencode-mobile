// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "BloodP2P",
    platforms: [.iOS(.v18), .macOS(.v15)],
    products: [
        .library(name: "BloodP2PKit", targets: ["BloodP2PKit"]),
    ],
    targets: [
        .binaryTarget(name: "BloodP2P", path: "BloodP2P.xcframework"),
        .target(
            name: "BloodP2PKit",
            dependencies: ["BloodP2P"],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .testTarget(
            name: "BloodP2PKitTests",
            dependencies: ["BloodP2PKit"],
            resources: [.copy("token-pair-v2.json")]
        ),
    ]
)
