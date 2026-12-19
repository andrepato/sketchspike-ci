import SwiftUI

/// The Models tab: the ladder as a delivery dashboard —
/// informational only. What each rung is, how big, how far
/// along, at what rate, and how much room is left. Nothing
/// here gates anything; the Create tab stays fully usable
/// while every number on this screen is still moving.
struct ModelsView: View {
    @EnvironmentObject private var viewModel: SketchViewModel
    @State private var confirmReclaim = false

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
                    detail: "Gemma 3 1B — writes titles and structured lyric sheets on-device. It starts after the draft music set below, so the first full-song render gets the bandwidth first.",
                    totalBytes: GemmaBundle.totalBytes,
                    status: viewModel.ladder.lyrics)
                if viewModel.tier == .int4 {
                    stageSections
                } else {
                    rungSection(
                        title: "Rung 2 · Music models (full songs)",
                        detail: "ACE-Step — renders a sketch's style and lyrics into a full neural performance. \(tierNote)",
                        totalBytes: SketchViewModel.bundleSizeBytes(for: viewModel.tier),
                        status: viewModel.ladder.fullSong)
                }

                Section("Storage") {
                    LabeledContent("Free space",
                                   value: SketchViewModel.formatBytes(viewModel.freeSpaceBytes))
                    LabeledContent("Writing model",
                                   value: SketchViewModel.formatBytes(GemmaBundle.totalBytes))
                    if viewModel.tier == .int4 {
                        LabeledContent("Draft set (stage 0)",
                                       value: SketchViewModel.formatBytes(SketchViewModel.stage0SizeBytes(for: viewModel.tier)))
                        LabeledContent("Full set (stage 1)",
                                       value: SketchViewModel.formatBytes(SketchViewModel.stage1SizeBytes(for: viewModel.tier)))
                    } else {
                        LabeledContent("Music models (large-device set)",
                                       value: SketchViewModel.formatBytes(SketchViewModel.bundleSizeBytes(for: viewModel.tier)))
                    }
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

    private var currentQualityText: String {
        guard let quality = viewModel.ladder.renderQuality else {
            return "— (not unlocked yet)"
        }
        return "\(quality.label) quality"
    }

    /// Build 2 (phone tier): the two delivery stages as their
    /// own sections — stage 0 unlocks rendering at Draft
    /// quality; stage 1 upgrades renders to Full quality in the
    /// background. The current render quality is stated plainly,
    /// and the draft reclaim appears only once the full set is
    /// in (the draft is then redundant — deleting it is the
    /// user's call, never automatic).
    @ViewBuilder
    private var stageSections: some View {
        Section {
            Text("A small draft music model — renders unlock as soon as it lands, at Draft quality. The planner, text encoder and VAE it needs arrive with it.")
                .font(.footnote)
                .foregroundStyle(.secondary)
            switch viewModel.ladder.renderQuality {
            case .draft, .full:
                Label("On device — full-song renders unlocked", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
            case nil:
                stageProgress(status: viewModel.ladder.fullSong,
                              totalBytes: SketchViewModel.stage0SizeBytes(for: viewModel.tier))
            }
        } header: {
            Text("Stage 0 · Draft set — first render (\(SketchViewModel.formatBytes(SketchViewModel.stage0SizeBytes(for: viewModel.tier))))")
        }

        Section {
            Text("The full-quality music model. It downloads in the background after the draft set and takes over renders when it lands — nothing waits for it.")
                .font(.footnote)
                .foregroundStyle(.secondary)
            if viewModel.ladder.renderQuality == .full {
                Label("On device — renders use Full quality", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
            } else if let upgrade = viewModel.ladder.fullSetUpgrade {
                stageProgress(status: upgrade,
                              totalBytes: SketchViewModel.stage1SizeBytes(for: viewModel.tier))
            } else if viewModel.deliveryStarted {
                stageProgress(status: viewModel.ladder.fullSong,
                              totalBytes: SketchViewModel.stage1SizeBytes(for: viewModel.tier))
            } else {
                LabeledContent("Status", value: "Starts after your first sketch")
                LabeledContent("Size", value: SketchViewModel.formatBytes(SketchViewModel.stage1SizeBytes(for: viewModel.tier)))
            }
            LabeledContent("Renders currently use", value: currentQualityText)
        } header: {
            Text("Stage 1 · Full set — quality upgrade (\(SketchViewModel.formatBytes(SketchViewModel.stage1SizeBytes(for: viewModel.tier))))")
        }

        if viewModel.draftReclaimableBytes > 0 {
            Section {
                Button(role: .destructive) {
                    confirmReclaim = true
                } label: {
                    Label("Delete the draft set — free \(SketchViewModel.formatBytes(viewModel.draftReclaimableBytes))",
                          systemImage: "trash")
                }
                Text("The full set is on device, so the draft set is no longer needed. Deleting it does not change render quality; it would only come back if the full set had to be repaired from scratch.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            } header: {
                Text("Reclaim space")
            }
            .confirmationDialog(
                "Delete the draft set?",
                isPresented: $confirmReclaim,
                titleVisibility: .visible
            ) {
                Button("Delete draft set", role: .destructive) {
                    viewModel.reclaimDraftSet()
                }
                Button("Keep it", role: .cancel) {}
            } message: {
                Text("Frees \(SketchViewModel.formatBytes(viewModel.draftReclaimableBytes)). Renders keep using the full set at Full quality.")
            }
        }
    }

    /// One stage's progress rows (shared shape with the rung
    /// sections: progress bar, bytes, rate, or the paused note).
    @ViewBuilder
    private func stageProgress(status: RungStatus, totalBytes: Int64) -> some View {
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
                           value: "\(SketchViewModel.formatBytes(status.bytesDownloaded)) of \(SketchViewModel.formatBytes(status.totalBytes > 0 ? status.totalBytes : totalBytes))")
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
