import Foundation
import ACEStepCore

// ace-harness <models-dir> <output.wav> [bits]
//
// Renders the Experiment 01 fixture through ACEStepPipeline
// with the split DiT pointed at the DRAFT halves (bits=2
// default) — the exact engine path the app uses for a Draft
// render (same bundles layout, same vaeChunk/vaeOverlap the
// app sets). The planner runs as it does in the app (the Exp
// 01 ggml fixture pinned bpm/key externally; the comparison is
// statistical, per the experiment's coherence criteria).
//
// models-dir layout = the app's Models directory:
//   ACE-Step-1.5-turbo-dit-2bit-conditions/
//   ACE-Step-1.5-turbo-dit-2bit-decoder/
//   ACE-Step-1.5-planner-0.6B-bf16/
//   ACE-Step-1.5-text-encoder-bf16/
//   ACE-Step-1.5-vae-fp32/

let args = CommandLine.arguments
guard args.count >= 3 else {
    FileHandle.standardError.write("usage: ace-harness <models-dir> <output.wav> [bits]\n".data(using: .utf8)!)
    exit(2)
}
let modelsDir = URL(fileURLWithPath: args[1], isDirectory: true)
let outputURL = URL(fileURLWithPath: args[2])
let bits = args.count >= 4 ? Int(args[3]) ?? 2 : 2
let conditionsName = bits == 2
    ? "ACE-Step-1.5-turbo-dit-2bit-conditions"
    : "ACE-Step-1.5-turbo-dit-\(bits)bit-conditions"
let decoderName = bits == 2
    ? "ACE-Step-1.5-turbo-dit-2bit-decoder"
    : "ACE-Step-1.5-turbo-dit-\(bits)bit-decoder"

ACEStepMemory.setCacheLimit(bytes: 128 << 20)

let bundles = ACEStepBundles(
    turbo: modelsDir.appendingPathComponent("ACE-Step-1.5-turbo-dit-4bit"),
    planner: modelsDir.appendingPathComponent("ACE-Step-1.5-planner-0.6B-bf16"),
    textEncoder: modelsDir.appendingPathComponent("ACE-Step-1.5-text-encoder-bf16"),
    vae: modelsDir.appendingPathComponent("ACE-Step-1.5-vae-fp32"),
    turboConditions: modelsDir.appendingPathComponent(conditionsName),
    turboDecoder: modelsDir.appendingPathComponent(decoderName)
)

let started = Date()
var pipe: ACEStepPipeline? = try ACEStepPipeline(
    bundles: bundles,
    dtype: .bfloat16,
    plannerBits: nil,
    ditBits: bits
)
print("pipeline ready in \(Date().timeIntervalSince(started))s; rendering fixture…")

var req = ACEStepRequest(
    caption: "Instrumental dusk jazz, warm electric piano, brushed drums, rounded upright bass, unhurried swing, clean stereo mix",
    lyrics: "[Instrumental]",
    language: "en",
    duration: 30,
    seed: 271_828
)
req.timestamps = false
req.vaeChunk = 128
req.vaeOverlap = 32

let song = try pipe!.generate(
    req,
    progress: { phase, done, total in
        print("  \(phase) \(done)/\(total)")
    },
    checkpoint: {}
)
pipe = nil
ACEStepMemory.clearCache()

try WAV.write16(song.audio, channels: song.channels, sampleRate: song.sampleRate, to: outputURL)
let meta = song.metadata
print("wrote \(outputURL.path): bpm \(meta.bpm.map(String.init) ?? "?"), "
    + "key \(meta.keyscale ?? "?"), duration \(meta.duration.map(String.init) ?? "?"), "
    + "channels \(song.channels), sampleRate \(song.sampleRate), "
    + "wall \(Date().timeIntervalSince(started))s")
