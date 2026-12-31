// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "FluxoraKit",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [
        .library(name: "FluxoraCore", targets: ["FluxoraCore"]),
        .library(name: "FluxoraRender", targets: ["FluxoraRender"]),
    ],
    targets: [
        .target(name: "FluxoraCore"),
        .target(
            name: "FluxoraRender",
            dependencies: ["FluxoraCore"],
            resources: [.process("Shaders")]
        ),
        .testTarget(name: "FluxoraCoreTests", dependencies: ["FluxoraCore"]),
        .testTarget(name: "FluxoraRenderTests", dependencies: ["FluxoraRender", "FluxoraCore"]),
    ],
    swiftLanguageModes: [.v5]
)
