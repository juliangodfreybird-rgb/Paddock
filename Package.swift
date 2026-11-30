// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "Paddock",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "BottleKit", targets: ["BottleKit"]),
        .executable(name: "paddock", targets: ["paddock"]),
        .executable(name: "PaddockApp", targets: ["PaddockApp"]),
    ],
    dependencies: [
        .package(url: "https://github.com/apple/swift-argument-parser", from: "1.5.0"),
    ],
    targets: [
        .target(name: "BottleKit", resources: [
            .copy("Resources/paddock-steamwebhelper-shim.exe"),
            .copy("Resources/winemac-dxmt-wine-staging-11.21.so"),
            .copy("Resources/mmdevapi-wine-staging-11.21.dll"),
        ]),
        .executableTarget(name: "paddock", dependencies: [
            "BottleKit",
            .product(name: "ArgumentParser", package: "swift-argument-parser"),
        ]),
        .executableTarget(name: "PaddockApp", dependencies: ["BottleKit"]),
        .testTarget(name: "BottleKitTests", dependencies: ["BottleKit"]),
    ]
)
