import SwiftUI
import UIKit

/// SketchSpike app entry. The delegate owns the pieces that
/// must exist before any view: the download-visibility
/// continued-processing handler (so a background download can
/// adopt its task), the generation handler, MetricKit, and the
/// downloaders' session restore — the Build 16 SongSpike
/// lesson, applied from day one.
final class SketchSpikeAppDelegate: NSObject, UIApplicationDelegate {
    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        MetricKitReporter.shared.register()
        DownloadVisibility.registerHandler()
        GenerationVisibility.registerHandler()
        // Rebuilds the download plans from disk + catalogue
        // (Build 30 reconciliation) and re-attaches adopted
        // background tasks. Safe before any network decision:
        // restore() never creates a plan on its own.
        ModelDownloader.shared.restore()
        GemmaDownloader.shared.restore()
        return true
    }

    func application(
        _ application: UIApplication,
        handleEventsForBackgroundURLSession identifier: String,
        completionHandler: @escaping () -> Void
    ) {
        // Route by session identifier — each downloader owns
        // its session's completion handler (SongSpike Build 9).
        if identifier == GemmaDownloader.backgroundSessionIdentifier {
            GemmaDownloader.shared.setBackgroundCompletionHandler(completionHandler, for: identifier)
            GemmaDownloader.shared.restore()
            return
        }
        ModelDownloader.shared.setBackgroundCompletionHandler(completionHandler, for: identifier)
        ModelDownloader.shared.restore()
    }
}

@main
struct SketchSpikeApp: App {
    @UIApplicationDelegateAdaptor(SketchSpikeAppDelegate.self) private var appDelegate

    var body: some Scene {
        WindowGroup {
            ContentView()
        }
    }
}
