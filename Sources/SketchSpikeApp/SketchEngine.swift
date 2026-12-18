import Foundation

/// SketchSpike rung 0: the bundled procedural sketch engine.
///
/// Pure Swift + Foundation only — no AVFoundation, no network, no
/// model files — so the exact shipping code compiles and runs in
/// the host tests, and a fresh install renders its first sketch
/// with zero bytes downloaded. The engine is deterministic: the
/// same (prompt, style, seed) always produces the same score and
/// the same PCM, byte for byte.
///
/// Shape: a style defines tempo, mode, a chord progression, drum
/// and bass patterns and synth voices. A seeded PRNG walks the
/// progression and writes a melody over it. The synth renders the
/// score sample-by-sample (oscillators + shaped noise, per-voice
/// envelopes, a feedback delay on the lead, tanh soft-clip) into
/// interleaved stereo PCM, then a 16-bit WAV writer packages it.

// MARK: - Deterministic PRNG

/// SplitMix64 — small, fast, identical on every platform.
struct SketchRNG: Sendable {
    private var state: UInt64

    init(seed: UInt64) { state = seed }

    mutating func next() -> UInt64 {
        state &+= 0x9E3779B97F4A7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        return z ^ (z >> 31)
    }

    /// Uniform in [0, 1).
    mutating func nextUnit() -> Double {
        Double(next() >> 11) / 9007199254740992.0
    }

    /// Integer in [0, bound).
    mutating func nextInt(_ bound: Int) -> Int {
        bound <= 1 ? 0 : Int(next() % UInt64(bound))
    }

    /// Pick from a weighted table of (value, weight).
    mutating func pick<T>(_ table: [(T, Int)]) -> T {
        let total = table.reduce(0) { $0 + $1.1 }
        var roll = nextInt(max(1, total))
        for (value, weight) in table {
            if roll < weight { return value }
            roll -= weight
        }
        return table[table.count - 1].0
    }
}

/// FNV-1a over the seed inputs — the sketch's identity hash.
enum SketchSeed {
    static func hash(prompt: String, style: SketchStyle, seed: UInt64) -> UInt64 {
        var h: UInt64 = 0xcbf29ce484222325
        func mix(_ byte: UInt8) {
            h ^= UInt64(byte)
            h &*= 0x100000001b3
        }
        for byte in prompt.utf8 { mix(byte) }
        mix(0x1F)
        for byte in style.rawValue.utf8 { mix(byte) }
        mix(0x1F)
        var s = seed
        for _ in 0..<8 { mix(UInt8(s & 0xFF)); s >>= 8 }
        return h
    }
}

// MARK: - Styles

enum SketchStyle: String, CaseIterable, Identifiable, Codable, Sendable {
    case pop
    case reggae
    case rock
    case electronic

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .pop: return "Pop"
        case .reggae: return "Reggae"
        case .rock: return "Rock"
        case .electronic: return "Electronic"
        }
    }

    var bpm: Double {
        switch self {
        case .pop: return 112
        case .reggae: return 74
        case .rock: return 128
        case .electronic: return 124
        }
    }

    /// Root note as a MIDI number (A1/C2 area for bass reference;
    /// harmony is built in scale degrees from the tonic).
    var tonicMIDI: Int {
        switch self {
        case .pop: return 60 - 12       // C
        case .reggae: return 57 - 12    // A
        case .rock: return 52           // E (melody register)
        case .electronic: return 57 - 12 // A
        }
    }

    var isMinor: Bool {
        switch self {
        case .pop: return false
        case .reggae: return true
        case .rock: return true
        case .electronic: return true
        }
    }

    /// Chord progression as scale degrees (0-based) over one
    /// 4-bar loop.
    var progression: [Int] {
        switch self {
        case .pop: return [0, 4, 5, 3]        // I V vi IV
        case .reggae: return [0, 0, 3, 4]     // i i VI VII (minor)
        case .rock: return [0, 0, 5, 4]       // i i VI VII-ish drive
        case .electronic: return [0, 5, 3, 4] // i VI III VII
        }
    }

    /// ACE-Step caption tags — the rung-2 render's style line and
    /// the Gemma SongStyle construction share these.
    var captionTags: String {
        switch self {
        case .pop: return "catchy pop, bright synths, dance beat, clear female vocals"
        case .reggae: return "reggae, offbeat guitar skank, deep bassline, relaxed female vocals"
        case .rock: return "classic rock, electric guitar, live drums, powerful female vocals"
        case .electronic: return "electronic dance, pulsing synths, four-on-the-floor beat, processed female vocals"
        }
    }
}

// MARK: - Score

enum SketchVoice: Sendable, Equatable {
    case kick, snare, hatClosed, hatOpen
    case bass, chord, lead
}

struct SketchNote: Sendable, Equatable {
    /// Start time in beats from the score's start.
    var startBeat: Double
    var lengthBeats: Double
    /// MIDI note (drums ignore pitch except kick/snare body).
    var midi: Int
    var voice: SketchVoice
    /// 0...1
    var velocity: Double
}

struct SketchScore: Sendable, Equatable {
    var style: SketchStyle
    var bpm: Double
    var totalBeats: Double
    var notes: [SketchNote]

    var durationSeconds: Double { totalBeats * 60.0 / bpm }
}

// MARK: - Score generation

enum SketchEngine {

    /// Section plan in bars, scaled to the requested duration.
    /// One bar = 4 beats. The plan always has intro/verse/chorus
    /// contrast so the sketch reads as a structured artefact.
    static func barCount(style: SketchStyle, durationSeconds: Int) -> Int {
        // The sketch contract is 30–60 s (the Create tab's only
        // choices); clamp the request BEFORE the bar maths so an
        // out-of-range caller can never produce a 100 s sketch
        // at a slow tempo via the 48-bar cap.
        let clamped = min(60, max(30, durationSeconds))
        let secondsPerBar = 4.0 * 60.0 / style.bpm
        let bars = Int((Double(clamped) / secondsPerBar).rounded())
        return min(48, max(8, bars))
    }

    static func score(prompt: String, style: SketchStyle, seed: UInt64, durationSeconds: Int) -> SketchScore {
        var rng = SketchRNG(seed: SketchSeed.hash(prompt: prompt, style: style, seed: seed))
        let bars = barCount(style: style, durationSeconds: durationSeconds)
        let totalBeats = Double(bars) * 4.0
        var notes: [SketchNote] = []

        // Section map: first 2 bars intro, last 2 outro, the rest
        // alternates verse (even blocks) / chorus (odd blocks) in
        // 4-bar blocks.
        func isChorus(bar: Int) -> Bool {
            let block = (bar - 2) / 4
            return block % 2 == 1
        }
        func isIntro(_ bar: Int) -> Bool { bar < 2 }
        func isOutro(_ bar: Int) -> Bool { bar >= bars - 2 }

        let scale: [Int] = style.isMinor
            ? [0, 2, 3, 5, 7, 8, 10]
            : [0, 2, 4, 5, 7, 9, 11]
        let penta: [Int] = style.isMinor ? [0, 3, 5, 7, 10] : [0, 2, 4, 7, 9]

        func chordMIDIs(degree: Int) -> [Int] {
            // Triad on the scale degree, in the harmony register.
            let root = style.tonicMIDI + 24 + scale[degree % 7] + 12 * (degree / 7)
            let third = scale[(degree + 2) % 7] - scale[degree % 7]
            let fifth = scale[(degree + 4) % 7] - scale[degree % 7]
            return [root, root + (third < 0 ? third + 12 : third), root + (fifth < 0 ? fifth + 12 : fifth)]
        }

        var melodyDegree = 4 // index into penta, walks from here
        for bar in 0..<bars {
            let barStart = Double(bar) * 4.0
            let degree = style.progression[bar % style.progression.count]
            let chords = chordMIDIs(degree: degree)
            let chorus = isChorus(bar: bar)
            let intro = isIntro(bar)
            let outro = isOutro(bar)
            let density: Double = outro ? 0.5 : (intro ? 0.6 : (chorus ? 1.0 : 0.8))

            // Drums.
            if !intro || bar >= 1 {
                for beat in 0..<4 {
                    let t = barStart + Double(beat)
                    switch style {
                    case .pop, .rock:
                        if beat % 2 == 0 { notes.append(drum(.kick, t, 0.95)) }
                        if beat % 2 == 1 { notes.append(drum(.snare, t, 0.9)) }
                    case .reggae:
                        // One-drop: kick+snare together on beat 3.
                        if beat == 2 {
                            notes.append(drum(.kick, t, 0.95))
                            notes.append(drum(.snare, t, 0.9))
                        }
                    case .electronic:
                        notes.append(drum(.kick, t, 0.95))
                        if beat % 2 == 1 { notes.append(drum(.snare, t, 0.75)) }
                    }
                    // Hats on 8ths (16ths for electronic).
                    let subdivisions = style == .electronic ? 4 : 2
                    for sub in 0..<subdivisions {
                        let ht = t + Double(sub) / Double(subdivisions)
                        let accent = sub == 0 ? 0.5 : 0.32
                        if rng.nextUnit() < 0.92 * density + 0.08 {
                            notes.append(drum(.hatClosed, ht, accent))
                        }
                    }
                    if style == .reggae {
                        // Skank: short chord stabs on the offbeats.
                        for off in [0.5, 1.5, 2.5, 3.5] {
                            for m in chords {
                                notes.append(SketchNote(
                                    startBeat: barStart + off, lengthBeats: 0.22,
                                    midi: m, voice: .chord, velocity: 0.34))
                            }
                        }
                    }
                }
                if chorus && style != .reggae {
                    notes.append(drum(.hatOpen, barStart + 3.5, 0.4))
                }
            }

            // Bass.
            if !intro {
                let bassRoot = chords[0] - 24
                let fifth = bassRoot + 7
                switch style {
                case .pop:
                    for step in 0..<8 {
                        let m = step % 4 == 3 ? fifth : bassRoot
                        notes.append(SketchNote(
                            startBeat: barStart + Double(step) * 0.5, lengthBeats: 0.42,
                            midi: m, voice: .bass, velocity: 0.62))
                    }
                case .rock:
                    for step in 0..<8 {
                        notes.append(SketchNote(
                            startBeat: barStart + Double(step) * 0.5, lengthBeats: 0.4,
                            midi: bassRoot, voice: .bass, velocity: 0.66))
                    }
                case .reggae:
                    // Syncopated, rests included — the reggae feel.
                    for (off, len) in [(0.0, 0.9), (1.5, 0.4), (2.0, 0.8), (3.5, 0.4)] {
                        let m = rng.pick([(bassRoot, 6), (fifth, 2), (bassRoot + 12, 1)])
                        notes.append(SketchNote(
                            startBeat: barStart + off, lengthBeats: len,
                            midi: m, voice: .bass, velocity: 0.7))
                    }
                case .electronic:
                    for step in 0..<16 {
                        let m = step % 8 == 6 ? fifth : (step % 2 == 0 ? bassRoot : bassRoot + 12)
                        notes.append(SketchNote(
                            startBeat: barStart + Double(step) * 0.25, lengthBeats: 0.2,
                            midi: m, voice: .bass, velocity: 0.55))
                    }
                }
            }

            // Chord pads (non-reggae styles; reggae's harmony is
            // the skank above).
            if style != .reggae && !intro {
                for m in chords {
                    notes.append(SketchNote(
                        startBeat: barStart, lengthBeats: 3.9,
                        midi: m, voice: .chord, velocity: chorus ? 0.20 : 0.15))
                }
            }

            // Melody: a seeded random walk on the pentatonic,
            // rhythm on the style's grid.
            if !intro {
                let stepsPerBar = style == .electronic ? 16 : 8
                let stepBeats = 4.0 / Double(stepsPerBar)
                var step = 0
                while step < stepsPerBar {
                    let onsetChance = (chorus ? 0.62 : 0.45) * density
                    if rng.nextUnit() < onsetChance {
                        melodyDegree = max(0, min(penta.count + 2,
                            melodyDegree + rng.pick([(-2, 1), (-1, 3), (0, 2), (1, 3), (2, 1)])))
                        let octave = melodyDegree >= penta.count ? 12 : 0
                        let m = style.tonicMIDI + 36 + penta[melodyDegree % penta.count] + octave
                        let lenSteps = rng.pick([(1, 3), (2, 4), (3, 1), (4, 1)])
                        notes.append(SketchNote(
                            startBeat: barStart + Double(step) * stepBeats,
                            lengthBeats: Double(lenSteps) * stepBeats * 0.92,
                            midi: m, voice: .lead, velocity: chorus ? 0.5 : 0.42))
                        step += lenSteps
                    } else {
                        step += 1
                    }
                }
            }
        }

        notes.sort { $0.startBeat < $1.startBeat }
        return SketchScore(style: style, bpm: style.bpm, totalBeats: totalBeats, notes: notes)
    }

    private static func drum(_ voice: SketchVoice, _ t: Double, _ v: Double) -> SketchNote {
        SketchNote(startBeat: t, lengthBeats: 0.25, midi: 0, voice: voice, velocity: v)
    }
}

// MARK: - Synthesis

enum SketchSynth {
    static let sampleRate: Double = 44_100

    static func midiHz(_ midi: Int) -> Double {
        440.0 * pow(2.0, Double(midi - 69) / 12.0)
    }

    /// Render interleaved stereo PCM. Deterministic: drum noise
    /// comes from a fixed-seed PRNG, never from system randomness.
    static func render(_ score: SketchScore) -> [Float] {
        let secondsPerBeat = 60.0 / score.bpm
        let totalSamples = Int((score.durationSeconds + 0.35) * sampleRate)
        var mix = [Float](repeating: 0, count: totalSamples * 2)
        var noise = SketchRNG(seed: 0x5EED_5EED_5EED_5EED)

        // Pre-render noise into a ring so hats/snare share one
        // deterministic stream.
        let noiseLength = 1 << 16
        var noiseTable = [Float](repeating: 0, count: noiseLength)
        for i in 0..<noiseLength {
            noiseTable[i] = Float(noise.nextUnit() * 2 - 1)
        }
        var noiseCursor = 0
        func nextNoise() -> Float {
            noiseCursor = (noiseCursor + 1) & (noiseLength - 1)
            return noiseTable[noiseCursor]
        }

        // Feedback delay for the lead bus (reggae/electronic
        // character; applied as a post pass on lead samples).
        var leadBus = [Float](repeating: 0, count: totalSamples)
        let delaySamples = Int(0.375 * 3 * secondsPerBeat * sampleRate) // dotted-8th
        let delayGain: Float = score.style == .reggae || score.style == .electronic ? 0.34 : 0.18

        func addTone(at start: Int, samples: Int, freq: Double, velocity: Float,
                     attack: Double, decayTau: Double, wave: (Double) -> Double,
                     pan: Float, vibratoHz: Double = 0, vibratoDepth: Double = 0) {
            let end = min(totalSamples, start + samples)
            guard start >= 0, end > start else { return }
            var phase = 0.0
            for i in start..<end {
                let t = Double(i - start) / sampleRate
                let env = min(1.0, t / max(0.001, attack)) * exp(-t / decayTau)
                let vib = vibratoDepth * sin(2 * Double.pi * vibratoHz * t)
                phase += 2 * Double.pi * (freq * (1 + vib)) / sampleRate
                let v = Float(wave(phase)) * velocity * Float(env)
                mix[i * 2] += v * (1 - max(0, pan))
                mix[i * 2 + 1] += v * (1 + min(0, pan))
            }
        }

        for note in score.notes {
            let start = Int(note.startBeat * secondsPerBeat * sampleRate)
            let length = max(1, Int(note.lengthBeats * secondsPerBeat * sampleRate))
            switch note.voice {
            case .kick:
                // Sine with a pitch drop.
                let end = min(totalSamples, start + Int(0.28 * sampleRate))
                guard end > start else { continue }
                var phase = 0.0
                for i in start..<end {
                    let t = Double(i - start) / sampleRate
                    let f = 45 + 85 * exp(-t * 38)
                    phase += 2 * Double.pi * f / sampleRate
                    let v = Float(sin(phase)) * Float(note.velocity) * Float(exp(-t * 11))
                    mix[i * 2] += v
                    mix[i * 2 + 1] += v
                }
            case .snare:
                let end = min(totalSamples, start + Int(0.19 * sampleRate))
                guard end > start else { continue }
                for i in start..<end {
                    let t = Double(i - start) / sampleRate
                    let n = nextNoise() * Float(exp(-t * 26)) * 0.7
                    let body = Float(sin(2 * Double.pi * 185 * t)) * Float(exp(-t * 30)) * 0.4
                    let v = (n + body) * Float(note.velocity)
                    mix[i * 2] += v
                    mix[i * 2 + 1] += v
                }
            case .hatClosed, .hatOpen:
                let dur = note.voice == .hatOpen ? 0.3 : 0.05
                let end = min(totalSamples, start + Int(dur * sampleRate))
                guard end > start else { continue }
                var prev: Float = 0
                for i in start..<end {
                    let t = Double(i - start) / sampleRate
                    let raw = nextNoise()
                    let hp = raw - prev * 0.94 // crude high-pass
                    prev = raw
                    let v = hp * Float(exp(-t * (note.voice == .hatOpen ? 14 : 90))) * Float(note.velocity) * 0.6
                    mix[i * 2] += v * 0.9
                    mix[i * 2 + 1] += v
                }
            case .bass:
                addTone(at: start, samples: length, freq: midiHz(note.midi),
                        velocity: Float(note.velocity) * 0.85,
                        attack: 0.004, decayTau: Double(length) / sampleRate * 0.9,
                        wave: { phase in
                            sin(phase) * 0.8 + sin(phase * 2) * 0.2
                        }, pan: 0)
            case .chord:
                // Soft saw: a few harmonics with rolled-off highs.
                addTone(at: start, samples: length, freq: midiHz(note.midi),
                        velocity: Float(note.velocity) * 0.5,
                        attack: 0.02, decayTau: Double(length) / sampleRate * 1.4,
                        wave: { phase in
                            sin(phase) + 0.5 * sin(phase * 2) + 0.25 * sin(phase * 3)
                        }, pan: Float(note.midi % 3 - 1) * 0.18)
            case .lead:
                // Render into the lead bus first (mono centre),
                // the delay pass below spreads it.
                let end = min(totalSamples, start + length)
                guard end > start else { continue }
                var phase = 0.0
                let freq = midiHz(note.midi)
                for i in start..<end {
                    let t = Double(i - start) / sampleRate
                    let env = min(1.0, t / 0.01) * exp(-t / (Double(length) / sampleRate * 0.75))
                    let vib = 0.004 * sin(2 * Double.pi * 5.2 * t)
                    phase += 2 * Double.pi * freq * (1 + vib) / sampleRate
                    let tri = 2 * abs(2 * (phase / (2 * Double.pi) - floor(phase / (2 * Double.pi) + 0.5))) - 1
                    leadBus[i] += Float(tri) * Float(note.velocity) * Float(env) * 0.6
                }
            }
        }

        // Lead bus → stereo with feedback delay.
        for i in 0..<totalSamples {
            var v = leadBus[i]
            if i >= delaySamples {
                v += leadBus[i - delaySamples] * 0 // dry path below uses mix echo instead
            }
            mix[i * 2] += v * 0.92
            mix[i * 2 + 1] += v * 0.92
            if i + delaySamples < totalSamples {
                mix[(i + delaySamples) * 2] += v * delayGain * 0.8
                mix[(i + delaySamples) * 2 + 1] += v * delayGain
            }
        }

        // Soft clip + normalise to a fixed peak so every sketch
        // lands at the same loudness.
        var peak: Float = 0
        for i in 0..<mix.count {
            mix[i] = tanh(mix[i])
            peak = max(peak, abs(mix[i]))
        }
        if peak > 0.001 {
            let gain = Float(0.89) / peak
            for i in 0..<mix.count { mix[i] *= gain }
        }
        return mix
    }

    /// 16-bit PCM WAV (RIFF) encoding of interleaved stereo PCM.
    static func wavData(pcm: [Float], sampleRate: Double = sampleRate) -> Data {
        let channels = 2
        let bitsPerSample = 16
        let byteRate = Int(sampleRate) * channels * bitsPerSample / 8
        let blockAlign = channels * bitsPerSample / 8
        let dataBytes = pcm.count * 2
        var data = Data(capacity: 44 + dataBytes)
        func appendASCII(_ s: String) { data.append(contentsOf: s.utf8) }
        func appendU32(_ v: UInt32) {
            var le = v.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }
        func appendU16(_ v: UInt16) {
            var le = v.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }
        appendASCII("RIFF")
        appendU32(UInt32(36 + dataBytes))
        appendASCII("WAVE")
        appendASCII("fmt ")
        appendU32(16)
        appendU16(1) // PCM
        appendU16(UInt16(channels))
        appendU32(UInt32(sampleRate))
        appendU32(UInt32(byteRate))
        appendU16(UInt16(blockAlign))
        appendU16(UInt16(bitsPerSample))
        appendASCII("data")
        appendU32(UInt32(dataBytes))
        for sample in pcm {
            let clamped = max(-1, min(1, sample))
            appendU16(UInt16(bitPattern: Int16(clamped * 32767)))
        }
        return data
    }
}
