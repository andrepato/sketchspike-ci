import SwiftUI

/// The Models tab: the ladder as a delivery dashboard —
/// informational only. What each rung is, how big, how far
/// along, at what rate, and how much room is left. Nothing
/// here gates anything; the Create tab stays fully usable
/// while every number on this screen is still moving.
struct ModelsView: View {
    @EnvironmentObject private var viewModel: SketchViewModel

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    VStack(alignment: .leading, spacing: 4) {
                        Label("Sketch engine — built in", systemImage: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                        Text("Procedural sketches work from the first second, with nothing downloaded. Models below arrive in the background and unlock new abilities in place — no restart, no waiting screen.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                } header: {
                    Text("How SketchSpike works")
                }

                rungSection(
                    title: "Rung 1 · Writing model (AI lyrics)",
                    detail: "Gemma 3 1B — writes titles and structured lyric sheets on-device.",
                    totalBytes: GemmaBundle.totalBytes,
                    status: viewModel.ladder.lyrics)
                rungSection(
                    title: "Rung 2 · Music models (full songs)",
                    detail: "ACE-Step — renders a sketch's style and lyrics into a full neural performance. \(tierNote)",
                    totalBytes: SketchViewModel.bundleSizeBytes(for: viewModel.tier),
                    status: viewModel.ladder.fullSong)

                Section("Storage") {
                    LabeledContent("Free space",
                                   value: SketchViewModel.formatBytes(viewModel.freeSpaceBytes))
                    LabeledContent("Writing model",
                                   value: SketchViewModel.formatBytes(GemmaBundle.totalBytes))
                    LabeledContent("Music models (\(viewModel.tier == .int4 ? "phone" : "large-device") set)",
                                   value: SketchViewModel.formatBytes(SketchViewModel.bundleSizeBytes(for: viewModel.tier)))
                }

                Section {
                    Text("Everything runs on this device. Prompts and lyrics never leave it; downloads are the only network traffic, and they resume automatically if the app closes.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("Models")
        }
    }

    private var tierNote: String {
        viewModel.tier == .int4
            ? "This device uses the split phone set: conditions and decoder load one at a time to fit its memory."
            : "This device uses the full-precision set."
    }

    @ViewBuilder
    private func rungSection(
        title: String,
        detail: String,
        totalBytes: Int64,
        status: RungStatus
    ) -> some View {
        Section {
            Text(detail)
                .font(.footnote)
                .foregroundStyle(.secondary)
            switch status.phase {
            case .ready:
                Label("On device — unlocked", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
            case .waitingForFirstSketch:
                LabeledContent("Status", value: "Starts after your first sketch")
                LabeledContent("Size", value: SketchViewModel.formatBytes(totalBytes))
            case .downloading, .verifying:
                ProgressView(value: status.fraction) {
                    Text(status.phase == .verifying ? "Verifying…" : "Downloading in the background")
                } currentValueLabel: {
                    Text("\(Int(status.fraction * 100))%")
                }
                LabeledContent("Progress",
                               value: "\(SketchViewModel.formatBytes(status.bytesDownloaded)) of \(SketchViewModel.formatBytes(status.totalBytes))")
                if let rate = status.rateBytesPerSecond, rate > 0 {
                    LabeledContent("Rate",
                                   value: "\(SketchViewModel.formatBytes(Int64(rate)))/s")
                }
            case .failed(let why):
                Label("Paused: \(why)", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
                Text("It retries in the background — keep using the app.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        } header: {
            Text(title)
        }
    }
}
