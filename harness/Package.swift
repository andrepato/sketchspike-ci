// swift-tools-version: 6.2
import PackageDescription

/// Build 2 gate harness: renders the Progressive Inference
/// Experiment 01 fixture through the app's OWN MLX pipeline
/// (the vendored ACEStepCore, with the Build 2 conditions-
/// quantisation patch) at stage-0 (2-bit draft) quality, on the
/// macOS CI runner. The WAV it writes is compared against Exp
/// 01's GGUF Q2_K reference stats by
/// ~/workspace/progressive-inference/exp01/tools/wavstats.py —
/// the hard gate that decides whether the MLX 2-bit set ships
/// as stage 0 or the build falls back to a 3-bit draft.
let package = Package(
    name: "ace-harness",
    // The vendored engine declares macOS 26 (its upstream
    // floor) — the harness must match it; CI runs on macos-26.
    platforms: [.macOS(.v26)],
    dependencies: [
        .package(path: "../vendor/mlx-ace-step-swift"),
    ],
    targets: [
        .executableTarget(
            name: "ace-harness",
            dependencies: [
                .product(name: "ACEStepCore", package: "mlx-ace-step-swift"),
            ],
            path: "Sources/ace-harness"
        ),
    ]
)
