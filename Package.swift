// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "AppArchiver",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "AppArchiverCore", targets: ["AppArchiverCore"]),
        .executable(name: "apparchiver", targets: ["apparchiver"]),
        .executable(name: "AppArchiverApp", targets: ["AppArchiverApp"]),
        .executable(name: "AppArchiverHelper", targets: ["AppArchiverHelper"]),
    ],
    targets: [
        .target(name: "AppArchiverCore", resources: [.copy("Profiles")]),
        .executableTarget(name: "apparchiver", dependencies: ["AppArchiverCore"]),
        .executableTarget(name: "AppArchiverApp", dependencies: ["AppArchiverCore"]),
        .executableTarget(name: "AppArchiverHelper", dependencies: ["AppArchiverCore"]),
        .testTarget(name: "AppArchiverCoreTests", dependencies: ["AppArchiverCore"]),
        .testTarget(name: "AppArchiverAppTests", dependencies: ["AppArchiverApp", "AppArchiverCore"]),
    ]
)
