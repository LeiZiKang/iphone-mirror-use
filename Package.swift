// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "iphone-mirror-use",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(name: "MirrorUseCore", targets: ["MirrorUseCore"]),
        .executable(name: "mirror-use", targets: ["MirrorUseCLI"]),
    ],
    targets: [
        .target(
            name: "MirrorUseCore",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("ApplicationServices"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("ImageIO"),
                .linkedFramework("ScreenCaptureKit"),
                .linkedFramework("UniformTypeIdentifiers"),
                .linkedFramework("Vision"),
            ]
        ),
        .executableTarget(
            name: "MirrorUseCLI",
            dependencies: ["MirrorUseCore"],
            linkerSettings: [
                .linkedFramework("Metal"),
                .linkedFramework("MetalKit"),
                .linkedFramework("QuartzCore"),
            ]
        ),
        .testTarget(
            name: "MirrorUseCoreTests",
            dependencies: ["MirrorUseCore", "MirrorUseCLI"]
        ),
    ]
)
