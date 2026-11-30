// swift-tools-version: 6.3

import PackageDescription

/// All of Tether's logic: shell environment capture, PTY + `posix_spawn`, output
/// buffering, persistence and the process manager. The app target is a thin SwiftUI
/// shell over this.
let package = Package(
    name: "ProcessKit",
    platforms: [.macOS(.v13)],
    products: [
        .library(name: "ProcessKit", targets: ["ProcessKit"]),
    ],
    targets: [
        .target(name: "ProcessKit"),
        .testTarget(name: "ProcessKitTests", dependencies: ["ProcessKit"]),
    ],
    swiftLanguageModes: [.v6]
)
