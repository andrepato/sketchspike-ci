import Foundation
#if canImport(UIKit)
import UIKit
#endif

/// SketchSpike's one view model: the ladder, the sketches, and
/// the diagnostics. Written fresh for the ladder UX; the pieces
/// it drives are the proven ones — ModelDownloader /
/// GemmaDownloader (delivery), GemmaSongwriter (rung 1),
/// MLXACEStepEngine (rung 2), RunLogger (records).
///
/// The zero-wait contract lives here: the app touches NO network
/// before the first sketch exists. Delivery starts the moment
/// the first sketch lands (a persisted flag), and on later
/// launches the downloaders' restore() (app delegate) plus this
/// model's start calls resume it.
@MainActor
final class SketchViewModel: ObservableObject {

    // MARK: Published state

    @Published private(set) var sketches: [Sketch] = []
    @Published var currentSketchID: UUID?

    @Published private(set) var ladder: LadderState = .initial
    @Published private(set) var bundleSnapshot = DownloadSnapshot.empty
    @Published private(set) var gemmaSnapshot = GemmaDownloadSnapshot.empty
    @Published private(set) var freeSpaceBytes: Int64 = -1

    @Published var promptText = ""
    @Published var selectedStyle: SketchStyle = .pop
    @Published var selectedDuration = 45

    @Published private(set) var isSketching = false
    @Published private(set) var isWritingLyrics = false
    @Published private(set) var lyricsStageLabel = ""
    @Published private(set) var isRendering = false
    @Published private(set) var renderStageLabel = ""
    @Published private(set) var renderFraction: Double?
    @Published var actionError: String?

    // Diagnostics (Create tab, bottom).
    @Published private(set) var lastMeasurementRow: String?
    @Published private(set) var lastFailure: FailureRecord?
    @Published private(set) var lastInterruption: InterruptionRecord?
    @Published private(set) var diagnosticsStageLabel = "Idle"
    @Published private(set) var liveMemoryMB: Double = 0
    @Published private(set) var peakMemoryMB: Double = 0

    // MARK: Dependencies and identity

    let store: SketchStore
    let documentsDirectory: URL
    private let runLogger: RunLogger
    private let engine: MusicEngine = MLXACEStepEngine()
    let tier: PlannerTier

    private var lyricsCancellation: CancellationFlag?
    private var renderCancellation: CancellationFlag?
    private var renderPeakSampler: RenderPeakSampler?
    private var memoryTimer: Timer?

    private static let deliveryStartedKey = "sketchspike.deliveryStarted"

    var deliveryStarted: Bool {
        UserDefaults.standard.bool(forKey: Self.deliveryStartedKey)
    }

    var currentSketch: Sketch? {
        guard let currentSketchID else { return sketches.first }
        return sketches.first { $0.id == currentSketchID } ?? sketches.first
    }

    var appBuild: String {
        Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"
    }

    init() {
        let documents = SketchStore.defaultDocumentsDirectory
        self.documentsDirectory = documents
        self.store = SketchStore(documentsDirectory: documents)
        self.runLogger = RunLogger(documentsDirectory: documents)
        self.tier = MusicTierChoice.tier(
            isPhone: DeviceInfo.modelIdentifier.hasPrefix("iPhone"))
        self.sketches = store.all()
        self.currentSketchID = sketches.first?.id

        // Diagnostics seeded FROM DISK at launch (the SongSpike
        // Build 33 lesson): the last failure, the last
        // interruption and the last run measurement are all
        // disk-loaded, whatever the last run's outcome was.
        self.lastFailure = FailureDiagnostics.latest(documentsDirectory: documents)
        self.lastInterruption = InterruptionDiagnostics.latest(documentsDirectory: documents)

        // A leftover render snapshot = a process that died
        // mid-render: convert it to the "killed" run row the
        // record owes, then clear it.
        if let leftover = RenderInProgressStore.load(documentsDirectory: documents) {
            RenderInProgressStore.clear(documentsDirectory: documents)
            let logger = runLogger
            Task {
                let number = await logger.nextRunNumber
                let record = leftover.killedRecord(runNumber: number)
                try? await logger.append(record)
                await self.refreshMeasurementRow()
            }
        } else {
            Task { await self.refreshMeasurementRow() }
        }

        wireDownloaders()
        if deliveryStarted {
            startDelivery()
        }
        refreshFreeSpace()
        startMemoryTimer()

        #if canImport(UIKit)
        NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                // With a live continued-processing grant the
                // render continues (that is what the grant is
                // for); without one, the SongSpike rule applies:
                // stop cleanly BEFORE iOS refuses a background
                // GPU submission.
                if self.isRendering, !GenerationVisibility.hasActiveTask {
                    self.renderCancellation?.requestBackgroundStop()
                }
                if self.isWritingLyrics {
                    self.lyricsCancellation?.requestBackgroundStop()
                }
            }
        }
        GenerationVisibility.onExpiration = { [weak self] in
            Task { @MainActor in
                self?.renderCancellation?.requestBackgroundStop()
            }
        }
        #endif
    }

    // MARK: Delivery wiring

    private func wireDownloaders() {
        ModelDownloader.shared.onSnapshot = { [weak self] snapshot in
            Task { @MainActor in
                guard let self else { return }
                self.bundleSnapshot = snapshot
                self.refreshLadder()
                self.refreshFreeSpace()
                self.maybeStartGemma()
            }
        }
        GemmaDownloader.shared.onSnapshot = { [weak self] snapshot in
            Task { @MainActor in
                guard let self else { return }
                self.gemmaSnapshot = snapshot
                self.refreshLadder()
                self.refreshFreeSpace()
            }
        }
        // Emit the current snapshots once so the first frame is
        // truthful even before any delegate callback lands.
        ModelDownloader.shared.restore()
        GemmaDownloader.shared.restore()
    }

    /// Build 2: Gemma's start is gated on stage 0 — while both
    /// are pending, stage 0 takes the bandwidth, because it
    /// unlocks the headline capability (the first full-song
    /// render). The gate opens the moment a render quality
    /// exists on disk; start() is idempotent, so re-calling is
    /// free. The single-set tier (int8) has no stage 0 distinct
    /// from the full set, so Gemma starts with the bundles
    /// there, exactly as Build 1 behaved.
    private var gemmaStartGateOpen: Bool {
        tier == .int8 || ModelBundles.renderQuality(for: tier) != nil
    }

    private func startDelivery() {
        ModelDownloader.shared.start(tier: tier)
        ModelDownloader.shared.repairScan(tier: tier)
        if gemmaStartGateOpen {
            GemmaDownloader.shared.start()
        }
    }

    /// Called on every bundle snapshot: the moment stage 0
    /// lands, Gemma's gate opens (its download then proceeds in
    /// parallel with stage 1).
    private func maybeStartGemma() {
        guard deliveryStarted, gemmaStartGateOpen else { return }
        GemmaDownloader.shared.start()
    }

    private func refreshLadder() {
        ladder = LadderReducer.resolve(
            deliveryStarted: deliveryStarted,
            gemma: Self.sourceState(from: gemmaSnapshot),
            stage0: Self.stage0State(from: bundleSnapshot, tier: tier),
            stage1: Self.stage1State(from: bundleSnapshot, tier: tier),
            quality: ModelBundles.renderQuality(for: tier))
    }

    private static func sourceState(from snapshot: GemmaDownloadSnapshot) -> LadderReducer.SourceState {
        switch snapshot.status {
        case .complete:
            return .complete
        case .failed(let why):
            return .failed(why)
        case .insufficientSpace(let needed, let available):
            return .failed("needs \(formatBytes(needed)) free, only \(formatBytes(available)) available")
        case .downloading, .validating:
            return .active(
                fraction: snapshot.overallFraction,
                downloaded: snapshot.bytesDownloaded,
                total: snapshot.bytesTotal,
                rate: snapshot.liveBytesPerSecond > 0 ? snapshot.liveBytesPerSecond : nil,
                verifying: snapshot.status == .validating || snapshot.verifyingFileName != nil)
        case .idle:
            return GemmaBundle.isDownloaded ? .complete : .notStarted
        }
    }

    /// Build 1's aggregate mapping — still the int8 tier's
    /// stage-0 input (its single set IS the rung's progress).
    private static func aggregateState(from snapshot: DownloadSnapshot, tier: PlannerTier) -> LadderReducer.SourceState {
        switch snapshot.status {
        case .complete:
            return .complete
        case .failed(let why):
            return .failed(why)
        case .insufficientSpace(let needed, let available):
            return .failed("needs \(formatBytes(needed)) free, only \(formatBytes(available)) available")
        case .downloading:
            return .active(
                fraction: snapshot.overallFraction,
                downloaded: snapshot.bytesDownloaded,
                total: snapshot.bytesTotal,
                rate: snapshot.liveBytesPerSecond > 0 ? snapshot.liveBytesPerSecond : nil,
                verifying: snapshot.isValidating)
        case .paused:
            return .active(
                fraction: snapshot.overallFraction,
                downloaded: snapshot.bytesDownloaded,
                total: snapshot.bytesTotal,
                rate: nil, verifying: false)
        case .idle:
            return ModelBundles.isTierReady(tier) ? .complete : .notStarted
        }
    }

    /// Build 2: stage 0's state for the ladder — settled-ness is
    /// checked FIRST (disk truth + the plan's stage aggregate),
    /// so a stage-1 failure or space block can never re-lock a
    /// rung stage 0 already unlocked.
    private static func stage0State(from snapshot: DownloadSnapshot, tier: PlannerTier) -> LadderReducer.SourceState {
        if tier == .int8 { return aggregateState(from: snapshot, tier: tier) }
        if ModelBundles.isDraftReady(tier) || snapshot.stage0Settled {
            return .complete
        }
        switch snapshot.status {
        case .complete:
            return .complete
        case .failed(let why):
            return .failed(why)
        case .insufficientSpace(let needed, let available):
            return .failed("needs \(formatBytes(needed)) free, only \(formatBytes(available)) available")
        case .downloading, .paused:
            let total = snapshot.stage0BytesTotal
            let done = snapshot.stage0BytesDownloaded
            return .active(
                fraction: total > 0 ? Double(done) / Double(total) : snapshot.overallFraction,
                downloaded: done,
                total: total > 0 ? total : snapshot.bytesTotal,
                rate: snapshot.status == .downloading && snapshot.liveBytesPerSecond > 0
                    ? snapshot.liveBytesPerSecond : nil,
                verifying: snapshot.isValidating)
        case .idle:
            return .notStarted
        }
    }

    /// Build 2: stage 1's state — drives only the upgrade
    /// progress line while renders run at Draft quality.
    private static func stage1State(from snapshot: DownloadSnapshot, tier: PlannerTier) -> LadderReducer.SourceState {
        if tier == .int8 { return .notStarted }
        if snapshot.stage1Settled { return .complete }
        switch snapshot.status {
        case .complete:
            return .complete
        case .failed(let why):
            return .failed(why)
        case .insufficientSpace(let needed, let available):
            return .failed("needs \(formatBytes(needed)) free, only \(formatBytes(available)) available")
        case .downloading, .paused:
            let total = snapshot.stage1BytesTotal
            let done = snapshot.stage1BytesDownloaded
            return .active(
                fraction: total > 0 ? Double(done) / Double(total) : 0,
                downloaded: done,
                total: total,
                rate: snapshot.status == .downloading && snapshot.liveBytesPerSecond > 0
                    ? snapshot.liveBytesPerSecond : nil,
                verifying: snapshot.isValidating)
        case .idle:
            return ModelBundles.isTierReady(tier) ? .complete : .notStarted
        }
    }

    // MARK: Rung 0 — create a sketch

    func createSketch() {
        guard !isSketching else { return }
        actionError = nil
        isSketching = true
        diagnosticsStageLabel = "Sketching…"
        let prompt = promptText.trimmingCharacters(in: .whitespacesAndNewlines)
        let style = selectedStyle
        let duration = selectedDuration
        let seed = UInt64.random(in: UInt64.min...UInt64.max)
        let started = Date()
        let thermalBefore = DeviceInfo.thermalStateName(ProcessInfo.processInfo.thermalState)

        Task {
            let result = await Task.detached(priority: .userInitiated) {
                () -> (score: SketchScore, wav: Data, sheet: TemplateLyrics.Sheet) in
                let score = SketchEngine.score(
                    prompt: prompt, style: style, seed: seed, durationSeconds: duration)
                let pcm = SketchSynth.render(score)
                let wav = SketchSynth.wavData(pcm: pcm)
                let sheet = TemplateLyrics.sheet(prompt: prompt, style: style, seed: seed)
                return (score, wav, sheet)
            }.value

            let id = UUID()
            let fileName = "\(id.uuidString)-sketch.wav"
            let fileURL = store.audioURL(for: fileName)
            do {
                try result.wav.write(to: fileURL, options: [.atomic])
            } catch {
                isSketching = false
                actionError = "Could not save the sketch audio: \(error.localizedDescription)"
                return
            }
            let sketch = Sketch(
                id: id,
                createdAt: Date(),
                prompt: prompt,
                style: style,
                seed: seed,
                durationSeconds: Int(result.score.durationSeconds.rounded()),
                title: result.sheet.title,
                caption: result.sheet.caption,
                lyrics: result.sheet.lyrics,
                lyricsSource: .template,
                sketchAudioFile: fileName,
                fullSongFile: nil,
                fullSongState: .notRendered,
                kept: false)
            store.add(sketch)
            sketches = store.all()
            currentSketchID = id
            isSketching = false
            diagnosticsStageLabel = "Idle"

            await appendRunRecord(
                kind: "Sketch (procedural)",
                caption: sketch.title,
                seed: seed,
                durationSeconds: sketch.durationSeconds,
                started: started,
                thermalBefore: thermalBefore,
                outcome: "completed",
                outputFileName: fileName,
                notes: "Rung 0 procedural render · \(result.score.notes.count) events · "
                    + "\(style.displayName) · no network used")

            // The zero-wait contract: delivery starts only now
            // that the first sketch exists.
            if !deliveryStarted {
                UserDefaults.standard.set(true, forKey: Self.deliveryStartedKey)
                startDelivery()
                refreshLadder()
            }
        }
    }

    // MARK: Rung 1 — Gemma lyrics

    func regenerateLyrics(for sketch: Sketch) {
        guard ladder.lyricsUnlocked, !isWritingLyrics, !isRendering else { return }
        actionError = nil
        isWritingLyrics = true
        lyricsStageLabel = "Writing…"
        diagnosticsStageLabel = "Writing lyrics…"
        let flag = CancellationFlag()
        lyricsCancellation = flag
        let started = Date()
        let thermalBefore = DeviceInfo.thermalStateName(ProcessInfo.processInfo.thermalState)
        let songStyle = Self.songStyle(for: sketch.style)
        let documents = documentsDirectory
        let cacheLimit = tier.mlxCacheLimitBytes

        Task {
            do {
                let written = try await GemmaSongwriter.shared.writeSong(
                    documentsDirectory: documents,
                    style: songStyle,
                    mlxCacheLimitBytes: cacheLimit,
                    cancellation: flag,
                    stage: { [weak self] label in
                        Task { @MainActor in self?.lyricsStageLabel = label }
                    })
                var updated = sketch
                updated.title = written.title
                updated.caption = written.caption
                updated.lyrics = written.lyrics
                updated.lyricsSource = .gemma
                store.update(updated)
                sketches = store.all()
                isWritingLyrics = false
                diagnosticsStageLabel = "Idle"
                await appendRunRecord(
                    kind: "Lyrics (Gemma)",
                    caption: written.title,
                    seed: sketch.seed,
                    durationSeconds: sketch.durationSeconds,
                    started: started,
                    thermalBefore: thermalBefore,
                    outcome: "completed",
                    outputFileName: nil,
                    notes: "Rung 1 Gemma lyrics · \(written.title)")
            } catch is CancellationError {
                isWritingLyrics = false
                diagnosticsStageLabel = "Idle"
                let source = flag.recordedStopSource
                if source == .backgroundStop || source == .unrecorded {
                    recordInterruption(stage: "writing", stageLabel: lyricsStageLabel, source: source)
                }
                await appendRunRecord(
                    kind: "Lyrics (Gemma)",
                    caption: sketch.title,
                    seed: sketch.seed,
                    durationSeconds: sketch.durationSeconds,
                    started: started,
                    thermalBefore: thermalBefore,
                    outcome: RunStopLabelling.outcome(for: source),
                    outputFileName: nil,
                    notes: RunStopLabelling.measurementNote(for: source))
            } catch {
                isWritingLyrics = false
                diagnosticsStageLabel = "Idle"
                actionError = (error as? GemmaWriterError)?.userMessage ?? error.localizedDescription
                recordFailure(stage: "writing", substep: lyricsStageLabel, error: error,
                              modelRepoID: GemmaBundle.repoID, modelDisplayName: GemmaBundle.displayName)
                await appendRunRecord(
                    kind: "Lyrics (Gemma)",
                    caption: sketch.title,
                    seed: sketch.seed,
                    durationSeconds: sketch.durationSeconds,
                    started: started,
                    thermalBefore: thermalBefore,
                    outcome: "failed",
                    outputFileName: nil,
                    notes: "\(error)")
            }
            lyricsCancellation = nil
        }
    }

    static func songStyle(for style: SketchStyle) -> SongStyle {
        if let preset = SongStyle.all.first(where: { $0.name == style.displayName }) {
            return preset
        }
        // Reggae has no SongSpike preset; construct it in the
        // same shape (the persona yields to the style).
        return SongStyle(
            name: "Reggae",
            captionTags: style.captionTags,
            register: "laid-back, roots-wise and warm",
            themes: ["a river that carries every worry out to sea",
                     "a grandmother's garden after the rain",
                     "the sound system on the corner at dusk",
                     "sailing home with the morning tide"],
            moods: ["relaxed and sunlit", "rootsy and wise", "warm and unhurried", "joyful and easy"])
    }

    // MARK: Rung 2 — full-song render

    func renderFullSong(for sketch: Sketch) {
        guard ladder.fullSongUnlocked, !isRendering, !isWritingLyrics else { return }
        // Disk-truth recheck immediately before the run (the
        // Build 24 lesson): never trust a state claim over the
        // catalogue + markers on disk. Build 2: the recheck
        // resolves the render QUALITY from disk — Full when the
        // full set is in, Draft when only stage 0 is.
        guard let quality = ModelBundles.renderQuality(for: tier) else {
            actionError = "The music models are not all on disk yet — check the Models tab."
            refreshLadder()
            return
        }
        actionError = nil
        isRendering = true
        renderStageLabel = "Starting…"
        renderFraction = nil
        diagnosticsStageLabel = "Rendering full song…"
        let flag = CancellationFlag()
        renderCancellation = flag
        let sampler = RenderPeakSampler()
        renderPeakSampler = sampler
        sampler.start()
        var working = sketch
        working.fullSongState = .rendering
        store.update(working)
        sketches = store.all()

        let started = Date()
        let thermalBefore = DeviceInfo.thermalStateName(ProcessInfo.processInfo.thermalState)
        let request = GenerationRequest(
            caption: sketch.caption,
            lyrics: sketch.lyrics,
            language: "en",
            durationSeconds: sketch.durationSeconds,
            seed: Int(truncatingIfNeeded: sketch.seed))
        let outputURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("sketchspike-render-\(sketch.id.uuidString).wav")
        RenderInProgressStore.save(
            RenderInProgressSnapshot(
                sketchID: sketch.id, title: sketch.title, startedAt: started,
                tier: tier.rawValue, durationSeconds: sketch.durationSeconds,
                seed: request.seed, lastStage: "starting", stagePeakMB: [:]),
            documentsDirectory: documentsDirectory)
        GenerationVisibility.begin(title: "Rendering '\(sketch.title)'")

        let stagePeaks = StagePeakTracker()
        Task {
            do {
                let output = try await engine.generate(
                    request,
                    bundlesDirectory: ModelBundles.modelsDirectory,
                    tier: tier,
                    quality: quality,
                    outputURL: outputURL,
                    cancellation: flag,
                    progress: { [weak self] beat in
                        stagePeaks.note(stage: beat.stage, samplerPeakMB: sampler.peakMB)
                        Task { @MainActor in
                            guard let self else { return }
                            self.renderStageLabel = Self.label(for: beat)
                            self.renderFraction = beat.fraction
                            GenerationVisibility.report(
                                fraction: beat.fraction ?? 0,
                                subtitle: Self.label(for: beat))
                            RenderInProgressStore.save(
                                RenderInProgressSnapshot(
                                    sketchID: sketch.id, title: sketch.title, startedAt: started,
                                    tier: self.tier.rawValue, durationSeconds: sketch.durationSeconds,
                                    seed: request.seed, lastStage: beat.stage,
                                    stagePeakMB: stagePeaks.peaks,
                                    decodeCurveMB: beat.decodeCurveMB,
                                    decodeWindowPeaksMB: beat.decodeWindowPeaksMB),
                                documentsDirectory: self.documentsDirectory)
                        }
                    })
                sampler.stop()
                let songFile = "\(sketch.id.uuidString)-song.wav"
                let destination = store.audioURL(for: songFile)
                try? FileManager.default.removeItem(at: destination)
                try FileManager.default.moveItem(at: outputURL, to: destination)
                var updated = sketch
                updated.fullSongFile = songFile
                updated.fullSongState = .rendered
                updated.fullSongQuality = quality.rawValue
                store.update(updated)
                sketches = store.all()
                isRendering = false
                diagnosticsStageLabel = "Idle"
                GenerationVisibility.end(success: true)
                RenderInProgressStore.clear(documentsDirectory: documentsDirectory)
                await appendRunRecord(
                    kind: "Full song (ACE-Step)",
                    caption: sketch.title,
                    seed: sketch.seed,
                    durationSeconds: sketch.durationSeconds,
                    started: started,
                    thermalBefore: thermalBefore,
                    outcome: "completed",
                    outputFileName: songFile,
                    notes: "Rung 2 neural render (\(quality.label) quality) · \(output.metadataSummary)",
                    peakMB: sampler.peakMB,
                    lastStage: stagePeaks.lastStage,
                    stagePeakMB: stagePeaks.peaks,
                    kernelPeakMB: MemorySampler.kernelPeakFootprintBytes().map(MemorySampler.megabytes),
                    decodePeakMB: output.decodeWindowPeaksMB?.max(),
                    decodeWindowPeaksMB: output.decodeWindowPeaksMB,
                    decodeCurveMB: output.decodeCurveMB,
                    thermalPacedSeconds: output.thermalPacedSeconds,
                    thermalTimeline: output.thermalTimeline)
            } catch is CancellationError {
                sampler.stop()
                isRendering = false
                diagnosticsStageLabel = "Idle"
                GenerationVisibility.end(success: false)
                RenderInProgressStore.clear(documentsDirectory: documentsDirectory)
                let source = flag.recordedStopSource
                var updated = sketch
                updated.fullSongState = .failed(RunStopLabelling.measurementNote(for: source))
                store.update(updated)
                sketches = store.all()
                if source == .backgroundStop || source == .unrecorded {
                    recordInterruption(stage: "performing", stageLabel: renderStageLabel, source: source)
                }
                await appendRunRecord(
                    kind: "Full song (ACE-Step)",
                    caption: sketch.title,
                    seed: sketch.seed,
                    durationSeconds: sketch.durationSeconds,
                    started: started,
                    thermalBefore: thermalBefore,
                    outcome: RunStopLabelling.outcome(for: source),
                    outputFileName: nil,
                    notes: RunStopLabelling.measurementNote(for: source),
                    peakMB: sampler.peakMB,
                    lastStage: stagePeaks.lastStage,
                    stagePeakMB: stagePeaks.peaks,
                    kernelPeakMB: MemorySampler.kernelPeakFootprintBytes().map(MemorySampler.megabytes))
            } catch {
                sampler.stop()
                isRendering = false
                diagnosticsStageLabel = "Idle"
                GenerationVisibility.end(success: false)
                RenderInProgressStore.clear(documentsDirectory: documentsDirectory)
                var updated = sketch
                updated.fullSongState = .failed("\(error)")
                store.update(updated)
                sketches = store.all()
                actionError = error.localizedDescription
                recordFailure(stage: "performing", substep: renderStageLabel, error: error,
                              modelRepoID: ModelBundles.repos(for: tier).map(\.repoID).joined(separator: ", "),
                              modelDisplayName: "ACE-Step (\(tier.rawValue) tier)")
                await appendRunRecord(
                    kind: "Full song (ACE-Step)",
                    caption: sketch.title,
                    seed: sketch.seed,
                    durationSeconds: sketch.durationSeconds,
                    started: started,
                    thermalBefore: thermalBefore,
                    outcome: "failed",
                    outputFileName: nil,
                    notes: "\(error)",
                    peakMB: sampler.peakMB,
                    lastStage: stagePeaks.lastStage,
                    stagePeakMB: stagePeaks.peaks,
                    kernelPeakMB: MemorySampler.kernelPeakFootprintBytes().map(MemorySampler.megabytes))
            }
            renderCancellation = nil
            renderPeakSampler = nil
        }
    }

    func cancelRender(source: RunStopSource) {
        renderCancellation?.cancel(source: source)
    }

    func cancelLyrics(source: RunStopSource) {
        lyricsCancellation?.cancel(source: source)
    }

    private static func label(for beat: EngineProgress) -> String {
        switch beat.stage {
        case "plan": return "Planning…"
        case "load-planner": return "Loading planner…"
        case "load-dit": return "Loading music model…"
        case "load-conditions": return "Loading conditions…"
        case "load-decoder": return "Loading decoder…"
        case "denoise": return "Composing…"
        case "load-vae": return "Loading decoder…"
        case "decode": return "Decoding audio…"
        case "vae-done": return "Finishing…"
        default:
            if let fraction = beat.fraction {
                return "\(beat.stage) \(Int(fraction * 100))%"
            }
            return beat.stage
        }
    }

    // MARK: Sketch management

    func toggleKept(_ sketch: Sketch) {
        var updated = sketch
        updated.kept.toggle()
        store.update(updated)
        sketches = store.all()
    }

    func deleteSketch(_ sketch: Sketch) {
        store.delete(id: sketch.id)
        sketches = store.all()
        if currentSketchID == sketch.id {
            currentSketchID = sketches.first?.id
        }
    }

    func select(_ sketch: Sketch) {
        currentSketchID = sketch.id
    }

    // MARK: Run records + diagnostics

    private func appendRunRecord(
        kind: String,
        caption: String,
        seed: UInt64,
        durationSeconds: Int,
        started: Date,
        thermalBefore: String,
        outcome: String,
        outputFileName: String?,
        notes: String,
        peakMB: Double? = nil,
        lastStage: String? = nil,
        stagePeakMB: [String: Double]? = nil,
        kernelPeakMB: Double? = nil,
        decodePeakMB: Double? = nil,
        decodeWindowPeaksMB: [Double]? = nil,
        decodeCurveMB: [Double]? = nil,
        thermalPacedSeconds: Double? = nil,
        thermalTimeline: String? = nil
    ) async {
        let number = await runLogger.nextRunNumber
        let record = RunRecord(
            id: number,
            date: started,
            deviceModel: DeviceInfo.modelIdentifier,
            osVersion: DeviceInfo.osVersion,
            tier: tier.rawValue,
            caption: caption,
            seed: Int(truncatingIfNeeded: seed),
            durationSeconds: durationSeconds,
            coldOrWarm: "n/a",
            wallSeconds: Date().timeIntervalSince(started),
            peakMemoryMB: peakMB ?? peakMemoryMB,
            thermalBefore: thermalBefore,
            thermalAfter: DeviceInfo.thermalStateName(ProcessInfo.processInfo.thermalState),
            batteryBeforePercent: nil,
            batteryAfterPercent: nil,
            outcome: outcome,
            outputFileName: outputFileName,
            notes: "\(kind) · \(notes)",
            lastStage: lastStage,
            stagePeakMB: stagePeakMB,
            kernelPeakMB: kernelPeakMB,
            mlxPeakMB: nil,
            decodePeakMB: decodePeakMB,
            decodeWindowPeaksMB: decodeWindowPeaksMB,
            decodeCurveMB: decodeCurveMB,
            thermalPacedSeconds: thermalPacedSeconds,
            thermalTimeline: thermalTimeline)
        try? await runLogger.append(record)
        await refreshMeasurementRow()
    }

    /// The measurement row is re-read FROM DISK at launch and at
    /// copy time (RunLogger's history is disk-loaded), and Keep
    /// never touches it — a successful run stays diagnosable.
    func refreshMeasurementRow() async {
        if let latest = await runLogger.latestRecord {
            lastMeasurementRow = RunLogger.measurementRow(latest)
        }
    }

    func diagnosticsText() async -> String {
        await refreshMeasurementRow()
        let failure = FailureDiagnostics.latest(documentsDirectory: documentsDirectory)
        let interruption = InterruptionDiagnostics.latest(documentsDirectory: documentsDirectory)
        lastFailure = failure
        lastInterruption = interruption
        return DiagnosticsText.assemble(
            date: Date(),
            appBuild: appBuild,
            deviceModel: DeviceInfo.modelIdentifier,
            osVersion: DeviceInfo.osVersion,
            failure: failure,
            interruption: interruption,
            stageLabel: diagnosticsStageLabel,
            liveMemoryMB: MemorySampler.megabytes(MemorySampler.footprintBytes() ?? 0),
            peakMemoryMB: peakMemoryMB,
            availableMemoryMB: MemorySampler.megabytes(MemorySampler.availableBytes()),
            thermalStateName: DeviceInfo.thermalStateName(ProcessInfo.processInfo.thermalState),
            measurementRow: lastMeasurementRow,
            rawOutput: RawWritingOutput.load(documentsDirectory: documentsDirectory))
    }

    func diagnosticsFiles() -> [DiagnosticsFileEntry] {
        DiagnosticsFileCatalog.available(in: documentsDirectory)
    }

    private func recordFailure(stage: String, substep: String, error: Error,
                               modelRepoID: String, modelDisplayName: String) {
        let nsError = error as NSError
        FailureDiagnostics.record(
            FailureRecord(
                date: ISO8601DateFormatter().string(from: Date()),
                stage: stage,
                substep: substep,
                errorType: String(reflecting: type(of: error)),
                errorDomain: nsError.domain,
                errorCode: nsError.code,
                errorDescription: "\(error)",
                localizedDescription: error.localizedDescription,
                modelRepoID: modelRepoID,
                modelDisplayName: modelDisplayName,
                modelFolder: ModelBundles.modelsDirectory.lastPathComponent,
                downloadMarkerPresent: nil,
                files: [],
                mlxError: nil,
                rawOutputFile: nil,
                peakMemoryMB: peakMemoryMB,
                availableMemoryMB: MemorySampler.megabytes(MemorySampler.availableBytes()),
                deviceModel: DeviceInfo.modelIdentifier,
                osVersion: DeviceInfo.osVersion,
                appBuild: appBuild),
            documentsDirectory: documentsDirectory)
        lastFailure = FailureDiagnostics.latest(documentsDirectory: documentsDirectory)
    }

    private func recordInterruption(stage: String, stageLabel: String, source: RunStopSource) {
        InterruptionDiagnostics.record(
            InterruptionRecord(
                date: ISO8601DateFormatter().string(from: Date()),
                stage: stage,
                stageLabel: stageLabel,
                source: source,
                peakMemoryMB: peakMemoryMB,
                availableMemoryMB: MemorySampler.megabytes(MemorySampler.availableBytes()),
                deviceModel: DeviceInfo.modelIdentifier,
                osVersion: DeviceInfo.osVersion,
                appBuild: appBuild),
            documentsDirectory: documentsDirectory)
        lastInterruption = InterruptionDiagnostics.latest(documentsDirectory: documentsDirectory)
    }

    // MARK: Housekeeping

    private func refreshFreeSpace() {
        if let values = try? documentsDirectory.resourceValues(
            forKeys: [.volumeAvailableCapacityForImportantUsageKey]),
           let capacity = values.volumeAvailableCapacityForImportantUsage {
            freeSpaceBytes = capacity
        }
    }

    private func startMemoryTimer() {
        memoryTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                let live = MemorySampler.megabytes(MemorySampler.footprintBytes() ?? 0)
                self.liveMemoryMB = live
                if live > self.peakMemoryMB { self.peakMemoryMB = live }
            }
        }
    }

    /// Approximate on-disk size of a tier's model set (the
    /// catalogue's per-repo estimates; exact byte counts arrive
    /// with the download plan and take over the displays).
    static func bundleSizeBytes(for tier: PlannerTier) -> Int64 {
        Int64(ModelBundles.repos(for: tier).reduce(0) { $0 + $1.approxMegabytes } * 1_000_000)
    }

    /// Build 2: stage 0's approximate size — the bytes between a
    /// fresh install and the first full-song render.
    static func stage0SizeBytes(for tier: PlannerTier) -> Int64 {
        Int64(ModelBundles.stage0Repos(for: tier).reduce(0) { $0 + $1.approxMegabytes } * 1_000_000)
    }

    /// Build 2: stage 1's approximate size (the Full upgrade).
    static func stage1SizeBytes(for tier: PlannerTier) -> Int64 {
        Int64(ModelBundles.stage1Repos(for: tier).reduce(0) { $0 + $1.approxMegabytes } * 1_000_000)
    }

    // MARK: Build 2 — draft reclaim

    /// The draft set's on-disk bytes, offered for reclaim in
    /// Models once the full set is in (the draft is then
    /// redundant). 0 whenever reclaim must not be offered —
    /// above all while the draft is the only render set.
    var draftReclaimableBytes: Int64 {
        guard tier == .int4, ModelBundles.isTierReady(tier) else { return 0 }
        return ModelBundles.draftDiTRepos(for: tier).reduce(0) {
            $0 + ModelCleanup.folderSize(at: ModelBundles.repoDirectory($1))
        }
    }

    /// Deletes the draft folders (user action in Models only —
    /// never automatic), records the reclaim in the cleanup log
    /// like every other removal, and prunes the plan so no scan
    /// tries to bring the folders back.
    func reclaimDraftSet() {
        guard tier == .int4, ModelBundles.isTierReady(tier) else { return }
        var removed: [CleanupRemovedFolder] = []
        for repo in ModelBundles.draftDiTRepos(for: tier) {
            let url = ModelBundles.repoDirectory(repo)
            guard FileManager.default.fileExists(atPath: url.path) else { continue }
            let bytes = ModelCleanup.folderSize(at: url)
            do {
                try FileManager.default.removeItem(at: url)
                removed.append(CleanupRemovedFolder(name: repo.folderName, bytes: bytes))
            } catch {
                continue
            }
        }
        if !removed.isEmpty {
            CleanupDiagnostics.record(
                CleanupRecord(
                    date: ISO8601DateFormatter().string(from: Date()),
                    tier: tier.rawValue,
                    removed: removed),
                documentsDirectory: documentsDirectory)
        }
        ModelDownloader.shared.prunePlan(tier: tier)
        refreshLadder()
        refreshFreeSpace()
    }

    static func formatBytes(_ bytes: Int64) -> String {
        if bytes < 0 { return "—" }
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        return formatter.string(fromByteCount: bytes)
    }
}

/// 250 ms footprint sampler for a render (the SongSpike cadence).
final class RenderPeakSampler: @unchecked Sendable {
    private let lock = NSLock()
    private var peak: Double = 0
    private var task: Task<Void, Never>?

    var peakMB: Double { lock.withLock { peak } }

    func start() {
        task = Task.detached {
            while !Task.isCancelled {
                let mb = MemorySampler.megabytes(MemorySampler.footprintBytes() ?? 0)
                self.lock.withLock { if mb > self.peak { self.peak = mb } }
                try? await Task.sleep(nanoseconds: 250_000_000)
            }
        }
    }

    func stop() { task?.cancel() }
}

/// Per-stage peak attribution from engine beats: each beat
/// stamps its stage with the sampler's running peak at that
/// moment (the SongSpike approach, simplified).
final class StagePeakTracker: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String: Double] = [:]
    private var last: String = ""

    var peaks: [String: Double] { lock.withLock { storage } }
    var lastStage: String { lock.withLock { last } }

    func note(stage: String, samplerPeakMB: Double) {
        lock.withLock {
            storage[stage] = max(storage[stage] ?? 0, samplerPeakMB)
            last = stage
        }
    }
}

/// The render's leftover snapshot — written at start and on
/// progress beats, deleted at run end. A copy still on disk at
/// launch means the process died mid-render (jetsam), and the
/// launch path converts it into the "killed" run row.
struct RenderInProgressSnapshot: Codable, Sendable {
    var sketchID: UUID
    var title: String
    var startedAt: Date
    var tier: String
    var durationSeconds: Int
    var seed: Int
    var lastStage: String
    var stagePeakMB: [String: Double]
    var decodeCurveMB: [Double]? = nil
    var decodeWindowPeaksMB: [Double]? = nil

    func killedRecord(runNumber: Int) -> RunRecord {
        RunRecord(
            id: runNumber,
            date: startedAt,
            deviceModel: DeviceInfo.modelIdentifier,
            osVersion: DeviceInfo.osVersion,
            tier: tier,
            caption: title,
            seed: seed,
            durationSeconds: durationSeconds,
            coldOrWarm: "n/a",
            wallSeconds: 0,
            peakMemoryMB: stagePeakMB.values.max() ?? 0,
            thermalBefore: "unknown",
            thermalAfter: "unknown",
            batteryBeforePercent: nil,
            batteryAfterPercent: nil,
            outcome: "killed",
            outputFileName: nil,
            notes: "Full song (ACE-Step) · Process died mid-run (leftover render snapshot). Last stage \(lastStage).",
            lastStage: lastStage,
            stagePeakMB: stagePeakMB,
            kernelPeakMB: nil,
            mlxPeakMB: nil,
            decodePeakMB: decodeWindowPeaksMB?.max(),
            decodeWindowPeaksMB: decodeWindowPeaksMB,
            decodeCurveMB: decodeCurveMB,
            thermalPacedSeconds: nil,
            thermalTimeline: nil)
    }
}

enum RenderInProgressStore {
    static let fileName = "render-inprogress.json"

    static func save(_ snapshot: RenderInProgressSnapshot, documentsDirectory: URL) {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(snapshot) else { return }
        try? data.write(
            to: documentsDirectory.appendingPathComponent(fileName), options: [.atomic])
    }

    static func load(documentsDirectory: URL) -> RenderInProgressSnapshot? {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let data = try? Data(contentsOf: documentsDirectory.appendingPathComponent(fileName)),
              let snapshot = try? decoder.decode(RenderInProgressSnapshot.self, from: data)
        else { return nil }
        return snapshot
    }

    static func clear(documentsDirectory: URL) {
        try? FileManager.default.removeItem(
            at: documentsDirectory.appendingPathComponent(fileName))
    }
}
