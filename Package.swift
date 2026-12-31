// swift-tools-version: 6.2
import Foundation
import PackageDescription

let enableSparkle = ProcessInfo.processInfo.environment["AIDES_ENABLE_SPARKLE"] == "1"
// The opt-out is for non-inference development tests only. Distribution always requires MLX.
let enableMLX = ProcessInfo.processInfo.environment["AIDES_ENABLE_MLX"] != "0"

var dependencies: [Package.Dependency] = [
    .package(url: "https://github.com/apple/swift-nio.git", exact: "2.106.1"),
    .package(url: "https://github.com/apple/swift-nio-ssl.git", exact: "2.39.1"),
    .package(url: "https://github.com/vapor/vapor.git", exact: "4.122.4"),
    .package(url: "https://github.com/swift-server/async-http-client.git", exact: "1.37.1")
]

var desktopDependencies: [Target.Dependency] = [
    "AidesCore",
    .product(name: "NIOCore", package: "swift-nio"),
    .product(name: "NIOPosix", package: "swift-nio"),
    .product(name: "NIOHTTP1", package: "swift-nio")
]
var executionDependencies: [Target.Dependency] = ["AidesCore"]
if enableMLX {
    dependencies += [
        .package(path: "Vendor/mlx-swift-lm"),
        .package(url: "https://github.com/ml-explore/mlx-swift", exact: "0.33.1"),
        .package(url: "https://github.com/huggingface/swift-transformers.git", exact: "1.4.0"),
        .package(url: "https://github.com/huggingface/swift-jinja.git", exact: "3.4.0")
    ]
    executionDependencies += [
        .product(name: "MLX", package: "mlx-swift"),
        .product(name: "MLXLLM", package: "mlx-swift-lm"),
        .product(name: "MLXVLM", package: "mlx-swift-lm"),
        .product(name: "MLXLMCommon", package: "mlx-swift-lm"),
        .product(name: "Tokenizers", package: "swift-transformers")
    ]
}
if enableSparkle {
    dependencies.append(.package(url: "https://github.com/sparkle-project/Sparkle.git", exact: "2.11.1"))
    desktopDependencies.append(.product(name: "Sparkle", package: "Sparkle"))
}

// Limit size optimization to the app's own Swift code. Keep MLX, its
// inference runtime and third-party dependencies on their normal settings.
let compactRelease: [SwiftSetting] = [.unsafeFlags(["-Osize"], .when(configuration: .release))]

let package = Package(
    name: "Aides",
    platforms: [.macOS(.v15)],
    products: [
        .executable(name: "AidesFormatRunner", targets: ["AidesFormatRunner"]),
        .executable(name: "AidesComponentRunner", targets: ["AidesComponentRunner"]),
        .executable(name: "AidesCanvasRunner", targets: ["AidesCanvasRunner"]),
        .executable(name: "AidesServer", targets: ["AidesServer"]),
        .executable(name: "AidesDesktop", targets: ["AidesDesktop"])
    ],
    dependencies: dependencies,
    targets: [
        .target(name: "AidesFormatSupport", path: "Sources/AidesCore/FormatSupport", swiftSettings: compactRelease),
        .target(name: "AidesCore", dependencies: ["AidesFormatSupport"], exclude: ["FormatSupport"],
                swiftSettings: compactRelease),
        .target(name: "QuickJS", path: "Vendor/quickjs", exclude: ["LICENSE", "README.md", "VERSION"],
                cSettings: [.define("CONFIG_VERSION", to: #""2026-06-04""#), .unsafeFlags(["-fwrapv", "-Wno-shorten-64-to-32"])]),
        .executableTarget(name: "AidesFormatRunner", dependencies: ["AidesFormatSupport"], swiftSettings: compactRelease),
        .executableTarget(name: "AidesComponentRunner", dependencies: ["QuickJS"]),
        .executableTarget(name: "AidesCanvasRunner", dependencies: ["QuickJS"]),
        .target(name: "AidesExecution", dependencies: executionDependencies),
        .executableTarget(
            name: "AidesServer",
            dependencies: [
                "AidesCore", "AidesExecution",
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOPosix", package: "swift-nio"),
                .product(name: "NIOHTTP1", package: "swift-nio"),
                .product(name: "NIOWebSocket", package: "swift-nio"),
                .product(name: "NIOTLS", package: "swift-nio"),
                .product(name: "NIOSSL", package: "swift-nio-ssl"),
                .product(name: "Vapor", package: "vapor"),
                .product(name: "AsyncHTTPClient", package: "async-http-client")
            ],
            swiftSettings: compactRelease + [.define("AIDES_RELEASE_BUILD", .when(configuration: .release))]
        ),
        .executableTarget(
            name: "AidesDesktop", dependencies: desktopDependencies,
            resources: [.process("Resources"), .copy("ComponentArtworkSeed")],
            swiftSettings: compactRelease
        ),
        .testTarget(name: "AidesDesktopTests", dependencies: ["AidesDesktop"]),
        .testTarget(name: "AidesCoreTests", dependencies: ["AidesCore"]),
        .testTarget(name: "AidesExecutionTests", dependencies: ["AidesExecution"]),
        .testTarget(name: "AidesServerTests", dependencies: ["AidesServer", "AidesCore", "AidesExecution"])
    ]
)
