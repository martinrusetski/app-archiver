import AppKit
import Sparkle
import SwiftUI

/// Sparkle checks for new versions in the appcast that the release workflow publishes. The feed
/// and the key that signs updates are in Info.plist. Sparkle asks on the second launch whether to
/// check automatically, and the switch in Settings changes it later.
@MainActor
final class Updates {
    static let shared = Updates()

    private let controller = SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: nil, userDriverDelegate: nil)
    var updater: SPUUpdater { controller.updater }

    func checkNow() { controller.checkForUpdates(nil) }
}

/// "Check for Updates…" in the app menu, off while a check is already under way.
struct CheckForUpdatesButton: View {
    @State private var canCheck = false

    var body: some View {
        Button("Check for Updates…") { Updates.shared.checkNow() }
            .disabled(!canCheck)
            .onReceive(Updates.shared.updater.publisher(for: \.canCheckForUpdates)) { canCheck = $0 }
    }
}

/// The switch in Settings. Sparkle remembers the choice itself.
struct AutomaticUpdatesToggle: View {
    @State private var isOn = Updates.shared.updater.automaticallyChecksForUpdates

    var body: some View {
        Toggle("Check for updates automatically", isOn: $isOn)
            .onChange(of: isOn) { _, value in Updates.shared.updater.automaticallyChecksForUpdates = value }
    }
}

@MainActor
enum AppLinks {
    static let repository = URL(string: "https://github.com/martinrusetski/app-archiver")!
    static let help = URL(string: "https://github.com/martinrusetski/app-archiver#readme")!

    /// The standard About panel, with a link to the source and the license under the version.
    static func showAbout() {
        let style = NSMutableParagraphStyle()
        style.alignment = .center
        let font = NSFont.systemFont(ofSize: NSFont.smallSystemFontSize)
        let credits = NSMutableAttributedString(string: "Source code on GitHub", attributes: [
            .link: repository, .font: font, .paragraphStyle: style,
        ])
        credits.append(NSAttributedString(string: "\nFree under the MIT License", attributes: [
            .font: font, .foregroundColor: NSColor.secondaryLabelColor, .paragraphStyle: style,
        ]))
        NSApp.orderFrontStandardAboutPanel(options: [.credits: credits])
        NSApp.activate()
    }
}
