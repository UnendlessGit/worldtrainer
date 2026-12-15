// swift-tools-version: 6.2
import PackageDescription

let mlx: [Target.Dependency] = [
    .product(name: "MLX", package: "mlx-swift"), .product(name: "MLXNN", package: "mlx-swift"),
    .product(name: "MLXRandom", package: "mlx-swift"), .product(name: "MLXFast", package: "mlx-swift"),
]

let package = Package(
    name: "WorldKit",
    platforms: [.macOS("26.0")],
    products: [
        .library(name: "WTCore", targets: ["WTCore"]),
        .library(name: "WTMedia", targets: ["WTMedia"]),
        .library(name: "WTModel", targets: ["WTModel"]),
        .library(name: "WTTraining", targets: ["WTTraining"]),
        .library(name: "WTRuntime", targets: ["WTRuntime"]),
        .executable(name: "wtctl", targets: ["wtctl"]),
        .executable(name: "wtprep", targets: ["wtprep"]),
    ],
    dependencies: [
        .package(url: "https://github.com/ml-explore/mlx-swift", .upToNextMinor(from: "0.33.0")),
    ],
    targets: [
        .target(name: "WTCore"),
        .target(name: "WTMedia", dependencies: ["WTCore"]),
        .target(name: "WTModel", dependencies: ["WTCore"] + mlx),
        .target(name: "WTTraining", dependencies: ["WTCore", "WTMedia", "WTModel"] + mlx),
        .target(name: "WTRuntime", dependencies: ["WTCore", "WTMedia", "WTModel"] + mlx),
        .executableTarget(name: "wtctl", dependencies: ["WTCore", "WTMedia", "WTModel", "WTTraining", "WTRuntime"]),
        // No MLX: builds with plain `swift build`, streams prepared frames to the research scripts.
        .executableTarget(name: "wtprep", dependencies: ["WTCore", "WTMedia"]),
        .testTarget(name: "WTCoreTests", dependencies: ["WTCore", "WTMedia"]),
        .testTarget(name: "WTEngineTests", dependencies: ["WTCore", "WTMedia", "WTModel", "WTTraining", "WTRuntime"] + mlx),
    ],
    swiftLanguageModes: [.v5]
)
