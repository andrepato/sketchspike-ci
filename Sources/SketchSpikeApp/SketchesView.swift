import SwiftUI

/// The Sketches tab: every saved sketch, newest first — play,
/// keep, share, delete, or jump back to it on Create.
struct SketchesView: View {
    @EnvironmentObject private var viewModel: SketchViewModel
    @EnvironmentObject private var player: AudioPlayer
    @State private var shareItem: ShareItem?

    var body: some View {
        NavigationStack {
            Group {
                if viewModel.sketches.isEmpty {
                    ContentUnavailableView(
                        "No sketches yet",
                        systemImage: "music.note",
                        description: Text("Create one on the Create tab — it takes seconds and needs no download."))
                } else {
                    List {
                        ForEach(viewModel.sketches) { sketch in
                            SketchRow(sketch: sketch, shareItem: $shareItem)
                                .swipeActions(edge: .trailing) {
                                    Button(role: .destructive) {
                                        viewModel.deleteSketch(sketch)
                                    } label: {
                                        Label("Delete", systemImage: "trash")
                                    }
                                    Button {
                                        viewModel.toggleKept(sketch)
                                    } label: {
                                        Label(sketch.kept ? "Unkeep" : "Keep",
                                              systemImage: sketch.kept ? "heart.slash" : "heart")
                                    }
                                    .tint(.pink)
                                }
                        }
                    }
                }
            }
            .navigationTitle("Sketches")
            .sheet(item: $shareItem) { item in
                ActivityShareSheet(item: item)
            }
        }
    }
}

private struct SketchRow: View {
    @EnvironmentObject private var viewModel: SketchViewModel
    @EnvironmentObject private var player: AudioPlayer
    let sketch: Sketch
    @Binding var shareItem: ShareItem?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(sketch.title)
                        .font(.headline)
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if sketch.kept {
                    Image(systemName: "heart.fill")
                        .foregroundStyle(.red)
                        .font(.caption)
                }
            }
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
                Button("Open") {
                    viewModel.select(sketch)
                }
                .font(.footnote)
                Button {
                    let file = sketch.fullSongFile ?? sketch.sketchAudioFile
                    let url = viewModel.store.audioURL(for: file)
                    if FileManager.default.fileExists(atPath: url.path) {
                        shareItem = ShareItem(url: url, subject: sketch.title)
                    }
                } label: {
                    Image(systemName: "square.and.arrow.up")
                }
                .accessibilityLabel("Share audio")
            }
        }
        .padding(.vertical, 2)
    }

    private var subtitle: String {
        var parts = [
            sketch.style.displayName,
            "\(sketch.durationSeconds) s",
            sketch.lyricsSource == .gemma ? "AI lyrics" : "Template lyrics",
        ]
        switch sketch.fullSongState {
        case .rendered: parts.append("full song ready")
        case .rendering: parts.append("rendering…")
        case .failed: parts.append("render stopped")
        case .notRendered: break
        }
        return parts.joined(separator: " · ")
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
}
