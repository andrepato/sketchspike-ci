import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// The Create tab: prompt + style → instant procedural sketch
/// (rung 0), the current sketch with its lyric sheet and the
/// ladder's unlock actions, and Diagnostics at the bottom.
struct CreateView: View {
    @EnvironmentObject private var viewModel: SketchViewModel
    @EnvironmentObject private var player: AudioPlayer

    var body: some View {
        NavigationStack {
            Form {
                Section("New sketch") {
                    TextField("A song about… (optional)", text: $viewModel.promptText, axis: .vertical)
                        .lineLimit(1...3)
                    Picker("Style", selection: $viewModel.selectedStyle) {
                        ForEach(SketchStyle.allCases) { style in
                            Text(style.displayName).tag(style)
                        }
                    }
                    Picker("Length", selection: $viewModel.selectedDuration) {
                        Text("30 s").tag(30)
                        Text("45 s").tag(45)
                        Text("60 s").tag(60)
                    }
                    Button {
                        viewModel.createSketch()
                    } label: {
                        Label(viewModel.isSketching ? "Sketching…" : "Create sketch",
                              systemImage: "waveform")
                    }
                    .disabled(viewModel.isSketching)
                    Text("Instant — drawn on-device by the built-in sketch engine. No download, no waiting.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }

                if let error = viewModel.actionError {
                    Section {
                        Label(error, systemImage: "exclamationmark.triangle")
                            .foregroundStyle(.red)
                    }
                }

                if let sketch = viewModel.currentSketch {
                    SketchCardView(sketch: sketch, isCurrent: true)
                }

                DiagnosticsSection()
            }
            .navigationTitle("SketchSpike")
        }
    }
}

/// One sketch: playback, lyric sheet, and the ladder actions
/// (AI lyrics / full-song render) with their unlock state
/// shown inline — a locked action explains its download
/// progress in place; it never blocks the screen.
struct SketchCardView: View {
    @EnvironmentObject private var viewModel: SketchViewModel
    @EnvironmentObject private var player: AudioPlayer
    let sketch: Sketch
    var isCurrent: Bool = false
    @State private var shareItem: ShareItem?

    var body: some View {
        Section {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text(sketch.title)
                        .font(.headline)
                    Spacer()
                    Button {
                        viewModel.toggleKept(sketch)
                    } label: {
                        Image(systemName: sketch.kept ? "heart.fill" : "heart")
                            .foregroundStyle(sketch.kept ? .red : .secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(sketch.kept ? "Unkeep" : "Keep")
                }
                Text("\(sketch.style.displayName) · \(sketch.durationSeconds) s · \(sketch.lyricsSource == .gemma ? "AI lyrics" : "Template lyrics")")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if sketch.fullSongFile != nil {
                    // Build 2: the rendered song carries the
                    // quality it was rendered at (Build 1 songs
                    // predate the stamp — they were all Full).
                    Text("Full song · \(sketch.fullSongQuality == "draft" ? "Draft" : "Full") quality")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                // Playback: sketch audio, or the rendered song
                // when one exists.
                HStack(spacing: 16) {
                    playButton(
                        url: viewModel.store.audioURL(for: sketch.sketchAudioFile),
                        label: "Sketch")
                    if let song = sketch.fullSongFile {
                        playButton(
                            url: viewModel.store.audioURL(for: song),
                            label: "Full song")
                    }
                    Spacer()
                    Button {
                        shareCurrentAudio()
                    } label: {
                        Image(systemName: "square.and.arrow.up")
                    }
                    .accessibilityLabel("Share audio")
                }

                DisclosureGroup("Lyrics") {
                    Text(sketch.lyrics)
                        .font(.footnote)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }

                ladderActions
            }
            .padding(.vertical, 4)
        } header: {
            if isCurrent { Text("Current sketch") }
        }
        .sheet(item: $shareItem) { item in
            ActivityShareSheet(item: item)
        }
    }

    private func playButton(url: URL, label: String) -> some View {
        let isThis = player.loadedURL == url
        return Button {
            if isThis {
                player.togglePlayPause()
            } else {
                player.load(url: url)
                player.togglePlayPause()
            }
        } label: {
            Label(
                isThis && player.isPlaying ? "Pause" : label,
                systemImage: isThis && player.isPlaying ? "pause.circle.fill" : "play.circle.fill")
                .font(.subheadline)
        }
        .buttonStyle(.plain)
    }

    private func shareCurrentAudio() {
        let file = sketch.fullSongFile ?? sketch.sketchAudioFile
        let url = viewModel.store.audioURL(for: file)
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        shareItem = ShareItem(url: url, subject: sketch.title)
    }

    @ViewBuilder
    private var ladderActions: some View {
        Divider()
        // Rung 1 — AI lyrics.
        if viewModel.ladder.lyricsUnlocked {
            if viewModel.isWritingLyrics {
                HStack {
                    ProgressView()
                    Text(viewModel.lyricsStageLabel)
                        .font(.footnote)
                    Spacer()
                    Button("Stop") {
                        viewModel.cancelLyrics(source: .userCancelCreate)
                    }
                    .font(.footnote)
                }
            } else {
                Button {
                    viewModel.regenerateLyrics(for: sketch)
                } label: {
                    Label("Rewrite lyrics with AI", systemImage: "text.badge.star")
                }
                .disabled(viewModel.isRendering)
            }
        } else {
            LadderProgressRow(
                title: "AI lyrics",
                status: viewModel.ladder.lyrics,
                sizeText: "Writing model · \(SketchViewModel.formatBytes(GemmaBundle.totalBytes))")
        }

        // Rung 2 — full-song render. Text-to-music from this
        // sketch's style + lyrics; the sketch audio itself is
        // NOT used as input (v1 has no cover/edit path), and
        // the copy says so.
        switch sketch.fullSongState {
        case .rendered:
            Label("Full song rendered from this sketch's style and lyrics.",
                  systemImage: "checkmark.circle")
                .font(.footnote)
                .foregroundStyle(.secondary)
            if viewModel.ladder.fullSongUnlocked {
                Button {
                    viewModel.renderFullSong(for: sketch)
                } label: {
                    Label("Render again", systemImage: "arrow.triangle.2.circlepath")
                }
                .disabled(viewModel.isRendering || viewModel.isWritingLyrics)
            }
        case .rendering:
            HStack {
                ProgressView()
                Text(viewModel.renderStageLabel)
                    .font(.footnote)
                Spacer()
                Button("Stop") {
                    viewModel.cancelRender(source: .userCancelCreate)
                }
                .font(.footnote)
            }
            if let fraction = viewModel.renderFraction {
                ProgressView(value: fraction)
            }
        case .failed(let why):
            Label("Last render stopped: \(why)", systemImage: "exclamationmark.circle")
                .font(.footnote)
                .foregroundStyle(.orange)
            renderButton
        case .notRendered:
            renderButton
        }
    }

    @ViewBuilder
    private var renderButton: some View {
        if viewModel.ladder.fullSongUnlocked {
            Button {
                viewModel.renderFullSong(for: sketch)
            } label: {
                Label("Render as full song · \(viewModel.ladder.renderQuality?.label ?? "Full") quality",
                      systemImage: "music.note")
            }
            .disabled(viewModel.isRendering || viewModel.isWritingLyrics)
            if viewModel.ladder.renderQuality == .draft {
                Text("The draft music model is on device, so renders work now. The full-quality model is still downloading in the background — renders switch to Full quality when it lands.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if let upgrade = viewModel.ladder.fullSetUpgrade,
                   upgrade.phase == .downloading || upgrade.phase == .verifying {
                    Text("Full set: \(Int((upgrade.fraction * 100).rounded()))% downloaded")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            Text("A neural performance of this style and lyric sheet — the sketch audio itself is not used as input.")
                .font(.caption)
                .foregroundStyle(.secondary)
        } else {
            LadderProgressRow(
                title: "Full-song render",
                status: viewModel.ladder.fullSong,
                sizeText: viewModel.tier == .int4
                    ? "Draft set (first render) · \(SketchViewModel.formatBytes(SketchViewModel.stage0SizeBytes(for: viewModel.tier)))"
                    : "Music models · \(SketchViewModel.formatBytes(SketchViewModel.bundleSizeBytes(for: viewModel.tier)))")
        }
    }
}

/// A locked rung's inline progress: what it is, how big, how
/// far along, at what rate — never a gate.
struct LadderProgressRow: View {
    let title: String
    let status: RungStatus
    let sizeText: String

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Image(systemName: "lock")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                Text(title)
                    .font(.subheadline)
                Spacer()
                Text(sizeText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            switch status.phase {
            case .waitingForFirstSketch:
                Text("Starts downloading after your first sketch.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            case .downloading, .verifying:
                ProgressView(value: status.fraction)
                Text(progressLine)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            case .failed(let why):
                Text("Download paused: \(why) — it retries in the background.")
                    .font(.caption)
                    .foregroundStyle(.orange)
            case .ready:
                EmptyView()
            }
        }
    }

    private var progressLine: String {
        var line = "Downloading in the background · "
            + "\(SketchViewModel.formatBytes(status.bytesDownloaded)) of \(SketchViewModel.formatBytes(status.totalBytes))"
        if status.phase == .verifying {
            line += " · verifying…"
        } else if let rate = status.rateBytesPerSecond, rate > 0 {
            line += " · \(SketchViewModel.formatBytes(Int64(rate)))/s"
        }
        return line
    }
}
