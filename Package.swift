// swift-tools-version: 6.0

import PackageDescription

let package = Package(
    name: "Kestrel",
    platforms: [.macOS("26.0")],
    products: [
        .library(name: "KestrelCore", targets: ["KestrelCore"]),
        .executable(name: "kestrel", targets: ["kestrel"]),
    ],
    dependencies: [],
    targets: [
        .target(
            name: "KestrelCore",
            dependencies: [],
            linkerSettings: [.linkedFramework("Hypervisor"), .linkedFramework("vmnet")]
        ),
        .executableTarget(
            name: "kestrel",
            dependencies: ["KestrelCore"],
            linkerSettings: [.linkedFramework("Hypervisor"), .linkedFramework("vmnet")]
        ),
        .testTarget(
            name: "KestrelTests",
            dependencies: ["KestrelCore"],
            linkerSettings: [.linkedFramework("Hypervisor"), .linkedFramework("vmnet")]
        ),
    ]
)
