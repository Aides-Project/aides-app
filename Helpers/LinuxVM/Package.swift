// swift-tools-version: 6.2
import PackageDescription

// Intentionally separate from the macOS 15 desktop and app server dependency graph.
let package = Package(
    name: "AidesLinuxVM",
    platforms: [.macOS("26.0")],
    dependencies: [
        .package(url: "https://github.com/apple/containerization.git", exact: "0.60.0")
    ],
    targets: [
        .executableTarget(name: "AidesLinuxVM", dependencies: [
            .product(name: "Containerization", package: "containerization"),
            .product(name: "ContainerizationIO", package: "containerization")
        ])
    ]
)
