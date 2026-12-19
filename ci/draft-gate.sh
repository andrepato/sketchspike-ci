#!/usr/bin/env bash
# draft-gate.sh — SketchSpike Build 2 HARD GATE (macOS CI only).
#
# Renders the Progressive Inference Experiment 01 fixture
# through the app's own MLX pipeline (vendored ACEStepCore with
# the Build 2 conditions-quantisation patch) at stage-0 draft
# quality, using the SHIPPED 2-bit draft halves downloaded from
# Hugging Face at their pinned revisions. The WAV lands in
# gate-out/ and is carried out of CI inside the dSYM artifact
# directory (see xtool-build.sh); the stats comparison against
# Exp 01's GGUF Q2_K reference happens locally with
# exp01/tools/wavstats.py. If this script fails, the build
# fails — no app artifact, no ship.
#
# Runs only when ci/RUN-DRAFT-GATE exists (xtool-build.sh
# checks); the marker is committed for the gate run and removed
# for ordinary builds.
set -euo pipefail

cd "$(dirname "$0")/.."
MODELS="gate-models"
OUT="gate-out"
mkdir -p "$MODELS" "$OUT"

fetch_repo() {
    # fetch_repo <repo-id> <revision> <folder-name>
    local repo="$1" rev="$2" folder="$3"
    echo "[draft-gate] fetching $repo @ $rev -> $folder"
    mkdir -p "$MODELS/$folder"
    local files
    files=$(python3 - "$repo" "$rev" <<'PYEOF'
import json, sys, urllib.request
repo, rev = sys.argv[1], sys.argv[2]
with urllib.request.urlopen(f"https://huggingface.co/api/models/{repo}/revision/{rev}") as r:
    info = json.load(r)
for sib in info["siblings"]:
    print(sib["rfilename"])
PYEOF
)
    local file
    while IFS= read -r file; do
        [ -n "$file" ] || continue
        mkdir -p "$MODELS/$folder/$(dirname "$file")"
        curl -fL --retry 3 -o "$MODELS/$folder/$file" \
            "https://huggingface.co/$repo/resolve/$rev/$file"
    done <<< "$files"
}

# Pinned revisions — the draft pins are the Build 2 uploads;
# planner / TE / VAE are the app's existing pins
# (ModelBundles.revision).
fetch_repo "andrepato/ACE-Step-1.5-turbo-dit-2bit-conditions" "2028da52257c3b164623fabf4b88b965b3381a41" "ACE-Step-1.5-turbo-dit-2bit-conditions"
fetch_repo "andrepato/ACE-Step-1.5-turbo-dit-2bit-decoder"    "6b78cd3b280a43722125846c9d38c4d222b51007" "ACE-Step-1.5-turbo-dit-2bit-decoder"
fetch_repo "mlx-community/ACE-Step-1.5-planner-0.6B-bf16"     "a79448e90aac930467b2626d694f18d7eef73d64" "ACE-Step-1.5-planner-0.6B-bf16"
fetch_repo "mlx-community/ACE-Step-1.5-text-encoder-bf16"     "e765a284adc856556bc66b4f58cbec11ef088e3d" "ACE-Step-1.5-text-encoder-bf16"
fetch_repo "mlx-community/ACE-Step-1.5-vae-fp32"              "6c44ae6694bf4611f1bf3f5a495f59ab20b8172a" "ACE-Step-1.5-vae-fp32"

echo "[draft-gate] models staged:"
du -sh "$MODELS"/*

echo "[draft-gate] building harness"
# The SwiftBuild build system is REQUIRED: it is what produces
# mlx-swift's Cmlx resource bundle with default.metallib (the
# PrepareMetalShaders rule) — a plain native `swift build`
# links fine but ships no metallib, and MLX dies at first GPU
# use ("Failed to load the default metallib", gate runs 2–4).
# The app build's own fallback uses the same build system.
# arm64 only: the runner is arm64, and the first SwiftBuild
# attempt died inside a whole-module -O frontend invocation
# while building BOTH archs (no diagnostics — a killed/crashed
# frontend); one arch halves that load.
(cd harness && swift build --build-system swiftbuild --arch arm64 -c release 2>&1 | tail -5)

HARNESS_BIN=$(find harness/.build -name "ace-harness" -type f -perm -111 | head -1)
test -n "$HARNESS_BIN" || { echo "[draft-gate] ERROR: ace-harness binary not found"; exit 1; }
echo "[draft-gate] harness binary: $HARNESS_BIN"
# MLX loads default.metallib from the Cmlx resource bundle
# (SWIFTPM_BUNDLE=mlx-swift_Cmlx, METAL_PATH=default.metallib);
# stage the bundle next to the binary if it isn't already.
CMLX_BUNDLE=$(find harness/.build -name "mlx-swift_Cmlx.bundle" -type d | head -1)
test -d "$CMLX_BUNDLE" || { echo "[draft-gate] ERROR: mlx-swift_Cmlx.bundle not found in products"; find harness/.build -name "*.metallib" | head; exit 1; }
echo "[draft-gate] Cmlx bundle: $CMLX_BUNDLE"
BIN_DIR=$(dirname "$HARNESS_BIN")
if [ ! -d "$BIN_DIR/mlx-swift_Cmlx.bundle" ]; then
    cp -R "$CMLX_BUNDLE" "$BIN_DIR/"
fi
ls "$BIN_DIR/mlx-swift_Cmlx.bundle"

echo "[draft-gate] rendering the Exp 01 fixture at draft quality (bits=2)"
"$HARNESS_BIN" "$MODELS" "$OUT/gate-render.wav" 2 \
    2>&1 | tee "$OUT/gate-render.log"
test -s "$OUT/gate-render.wav"
ls -la "$OUT"
echo "[draft-gate] render complete"
