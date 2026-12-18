import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// SketchSpike's shell: Create / Sketches / Models. The app
/// opens on Create and is usable instantly — nothing in this
/// shell ever waits on a download.
struct ContentView: View {
    @StateObject private var viewModel = SketchViewModel()
    @StateObject private var player = AudioPlayer()

    var body: some View {
        TabView {
            CreateView()
                .tabItem { Label("Create", systemImage: "wand.and.stars") }
            SketchesView()
                .tabItem { Label("Sketches", systemImage: "music.note.list") }
            ModelsView()
                .tabItem { Label("Models", systemImage: "shippingbox") }
        }
        // iPadOS 26 renders the default TabView as a floating
        // capsule at the TOP on iPad; `.tabBarOnly` pins the
        // conventional bottom tab bar on every device, so the
        // iPad presents exactly the tabs the iPhone does
        // (SongSpike Build 28 lesson).
        .tabViewStyle(.tabBarOnly)
        .environmentObject(viewModel)
        .environmentObject(player)
    }
}

#if canImport(UIKit)
/// One on-disk file to share, built at tap time (SongSpike
/// Build 19's share path).
struct ShareItem: Identifiable {
    let id = UUID()
    let url: URL
    let subject: String
}

/// Vends ONE on-disk file to the activity sheet as the file
/// itself, with a subject line (ported from SongSpike).
final class FileActivityItemSource: NSObject, UIActivityItemSource {
    private let url: URL
    private let subjectText: String

    init(url: URL, subject: String) {
        self.url = url
        self.subjectText = subject
    }

    func activityViewControllerPlaceholderItem(
        _ activityViewController: UIActivityViewController
    ) -> Any {
        url
    }

    func activityViewController(
        _ activityViewController: UIActivityViewController,
        itemForActivityType activityType: UIActivity.ActivityType?
    ) -> Any? {
        url
    }

    func activityViewController(
        _ activityViewController: UIActivityViewController,
        subjectForActivityType activityType: UIActivity.ActivityType?
    ) -> String {
        subjectText
    }
}

/// UIActivityViewController behind a SwiftUI sheet, anchored
/// for the iPad popover (SongSpike Build 28: an unanchored
/// popover is the classic iPad-only share failure).
struct ActivityShareSheet: UIViewControllerRepresentable {
    let item: ShareItem

    func makeUIViewController(context: Context) -> UIActivityViewController {
        let controller = UIActivityViewController(
            activityItems: [FileActivityItemSource(url: item.url, subject: item.subject)],
            applicationActivities: nil)
        if let popover = controller.popoverPresentationController {
            popover.sourceView = controller.view
            let screen = UIScreen.main.bounds
            popover.sourceRect = CGRect(
                x: screen.midX, y: screen.midY, width: 0, height: 0)
            popover.permittedArrowDirections = []
        }
        return controller
    }

    func updateUIViewController(
        _ uiViewController: UIActivityViewController, context: Context
    ) {}
}
#endif
