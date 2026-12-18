// swift-tools-version: 6.2

import Foundation
import PackageDescription

/// SketchSpike — the zero-wait spike. The ACE-Step engine dependency
/// is opt-in via the environment (the SongSpike/Perotta pattern):
/// without SKETCHSPIKE_WITH_ACE=1 the manifest never resolves the
/// engine package, so the shell builds and the app runs with the
/// engine adapter in its not-integrated state. With it, the vendored
/// mlx-ace-step-swift (v0.3.0 @ fc9e4be, manifest patched to declare
/// .iOS(.v17)) plus the Gemma writing stack (mlx-swift-lm 3.32.3,
/// swift-transformers 1.4.0, mlx-swift 0.32.3 — the exact pins
/// SongSpike Build 32 ships) resolve.
let withACE = ProcessInfo.processInfo.environment["SKETCHSPIKE_WITH_ACE"] != nil

var packageDependencies: [Package.Dependency] = []
var appDependencies: [Target.Dependency] = []

if withACE {
    packageDependencies.append(
        .package(path: "vendor/mlx-ace-step-swift"))
    appDependencies.append(
        .product(name: "ACEStepCore", package: "mlx-ace-step-swift"))
    packageDependencies.append(
        .package(
            url: "https://github.com/ml-explore/mlx-swift-lm.git", exact: "3.32.3",
            traits: ["FoundationModelsIntegration"]))
    packageDependencies.append(
        .package(url: "https://github.com/huggingface/swift-transformers.git", exact: "1.4.0"))
    packageDependencies.append(
        .package(url: "https://github.com/ml-explore/mlx-swift", exact: "0.32.3"))
    appDependencies.append(contentsOf: [
        .product(name: "MLXLLM", package: "mlx-swift-lm"),
        .product(name: "MLXLMCommon", package: "mlx-swift-lm"),
        .product(name: "MLXHuggingFace", package: "mlx-swift-lm"),
        .product(name: "Tokenizers", package: "swift-transformers"),
        .product(name: "MLX", package: "mlx-swift"),
    ])
}

let package = Package(
    name: "SketchSpike",
    platforms: [
        // Floor 26.0: xtool/SwiftPM stamps LC_BUILD_VERSION sdk from
        // this declared floor, and Apple requires sdk >= 26 for
        // uploads (SongSpike Build 1's 90725 lesson). The spike
        // targets André's iOS 26/27 devices only.
        .iOS("26.0"),
    ],
    products: [
        .library(name: "SketchSpikeApp", targets: ["SketchSpikeApp"]),
    ],
    dependencies: packageDependencies,
    targets: [
        .target(
            name: "SketchSpikeApp",
            dependencies: appDependencies,
            path: "Sources/SketchSpikeApp"
        ),
    ]
)
