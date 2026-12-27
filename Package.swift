// swift-tools-version: 6.0

import PackageDescription

let package = Package(
    name: "xcgate",
    platforms: [
        .macOS(.v14),
    ],
    products: [
        .library(
            name: "XCGateCore",
            targets: ["XCGateCore"]
        ),
        .executable(
            name: "xcgate",
            targets: ["xcgate"]
        ),
    ],
    targets: [
        .target(
            name: "XCGateCore",
            swiftSettings: [
                .swiftLanguageMode(.v6),
            ]
        ),
        .executableTarget(
            name: "xcgate",
            dependencies: ["XCGateCore"],
            swiftSettings: [
                .swiftLanguageMode(.v6),
            ]
        ),
        .testTarget(
            name: "XCGateTests",
            dependencies: ["XCGateCore"],
            swiftSettings: [
                .swiftLanguageMode(.v6),
            ]
        ),
    ]
)
