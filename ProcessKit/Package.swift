// swift-tools-version: 6.3
// The swift-tools-version declares the minimum version of Swift required to build this package.

import PackageDescription

let package = Package(
    name: "ProcessKit",
    platforms: [.macOS(.v13)],
    products: [
        // Products define the executables and libraries a package produces, making them visible to other packages.
        .library(
            name: "ProcessKit",
            targets: ["ProcessKit"]
        ),
    ],
    targets: [
        // Targets are the basic building blocks of a packqage, defining a module or a test suite.
        // Targets can depend on other targets in this package and products from dependencies.
        .target(
            name: "ProcessKit"
        ),
        .testTarget(
            name: "ProcessKitTests",
            dependencies: ["ProcessKit"]
        ),
    ],
    swiftLanguageModes: [.v6]
)
