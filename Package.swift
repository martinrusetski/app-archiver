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
        .executable(name: "AppArchiverShortcut", targets: ["AppArchiverShortcut"]),
    ],
    dependencies: [
        // In-app updates. scripts/build-app.sh puts Sparkle.framework in Contents/Frameworks.
        .package(url: "https://github.com/sparkle-project/Sparkle", from: "2.6.0"),
    ],
    targets: [
        .target(name: "AppArchiverCore", resources: [.copy("Profiles")]),
        .executableTarget(name: "apparchiver", dependencies: ["AppArchiverCore"]),
        .executableTarget(
            name: "AppArchiverApp",
            dependencies: ["AppArchiverCore", .product(name: "Sparkle", package: "Sparkle")],
            // Finds Sparkle.framework in Contents/Frameworks once the app is assembled.
            linkerSettings: [.unsafeFlags(["-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks"])]
        ),
        .executableTarget(name: "AppArchiverHelper", dependencies: ["AppArchiverCore"]),
        // Kept apart from the core so it stays small: every shortcut holds a copy.
        .executableTarget(name: "AppArchiverShortcut"),
        .testTarget(name: "AppArchiverCoreTests", dependencies: ["AppArchiverCore"]),
        .testTarget(name: "AppArchiverAppTests", dependencies: ["AppArchiverApp", "AppArchiverCore"]),
    ]
)
