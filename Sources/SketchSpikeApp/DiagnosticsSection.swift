import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// The Diagnostics section (Create tab, bottom) — built in
/// from day one with the SongSpike Build 33 lesson applied:
/// the LAST RUN MEASUREMENT is seeded from disk at launch and
/// re-read at copy time, and Keep never clears it, so a
/// successful run is exactly as diagnosable as a failed one.
/// runs.csv AND runs.json are both shareable.
struct DiagnosticsSection: View {
    @EnvironmentObject private var viewModel: SketchViewModel
    @State private var shareItem: ShareItem?
    @State private var copied = false

    var body: some View {
        Section("Diagnostics") {
            LabeledContent("Stage", value: viewModel.diagnosticsStageLabel)
            LabeledContent("Memory now",
                           value: String(format: "%.0f MB", viewModel.liveMemoryMB))
            LabeledContent("Peak this session",
                           value: String(format: "%.0f MB", viewModel.peakMemoryMB))

            if let row = viewModel.lastMeasurementRow {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Last run measurement")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text(row)
                        .font(.caption2)
                        .textSelection(.enabled)
                }
            } else {
                Text("No runs recorded yet — create a sketch and its measurement lands here.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }

            if let failure = viewModel.lastFailure {
                DisclosureGroup("Last failure — \(failure.oneLine)") {
                    Text(failure.detailText)
                        .font(.caption2)
                        .textSelection(.enabled)
                }
            }
            if let interruption = viewModel.lastInterruption {
                DisclosureGroup("Last interruption — \(interruption.oneLine)") {
                    Text(interruption.detailText)
                        .font(.caption2)
                        .textSelection(.enabled)
                }
            }

            Button {
                copyDiagnostics()
            } label: {
                Label(copied ? "Copied ✓" : "Copy diagnostics",
                      systemImage: copied ? "checkmark" : "doc.on.doc")
            }

            ForEach(viewModel.diagnosticsFiles()) { entry in
                Button {
                    shareItem = ShareItem(
                        url: entry.url,
                        subject: "SketchSpike \(entry.displayName)")
                } label: {
                    Label("Share \(entry.displayName)", systemImage: "square.and.arrow.up")
                }
            }
        }
        .sheet(item: $shareItem) { item in
            ActivityShareSheet(item: item)
        }
        .task {
            await viewModel.refreshMeasurementRow()
        }
    }

    private func copyDiagnostics() {
        Task {
            let text = await viewModel.diagnosticsText()
            #if canImport(UIKit)
            UIPasteboard.general.string = text
            #endif
            copied = true
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            copied = false
        }
    }
}
