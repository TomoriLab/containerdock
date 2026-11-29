// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "containerdock",
    platforms: [.macOS(.v26)],
    products: [.executable(name: "containerdock", targets: ["ContainerDockCLI"])],
    dependencies: [.package(url: "https://github.com/apple/container.git", exact: "1.7.1")],
    targets: [
        .target(name: "ContainerDockCore"),
        .target(name: "ContainerDockApple", dependencies: [
            "ContainerDockCore",
            .product(name: "ContainerAPIClient", package: "container"),
            .product(name: "ContainerResource", package: "container"),
        ]),
        .executableTarget(
            name: "ContainerDockCLI",
            dependencies: ["ContainerDockApple", "ContainerDockCore"],
            resources: [.copy("Resources/containerdock-guest-arm64.oci.tar")]
        ),
        .testTarget(name: "ContainerDockCoreTests", dependencies: ["ContainerDockCore"]),
    ]
)
