import AppArchiverCore
import AppKit
import ServiceManagement

extension AppModel {
    enum HelperState: Equatable {
        case checking
        case notInstalled
        /// Registered, but the user hasn't allowed it in System Settings yet.
        case needsApproval
        case running
        /// Allowed, but it doesn't answer, usually because it was just installed or updated.
        case notAnswering
        /// This copy of the app can't install it, such as one built without a developer signature.
        case unavailable(String)
        case failed(String)

        var isRunning: Bool { self == .running }
    }

    private var helperService: SMAppService { SMAppService.daemon(plistName: HelperInfo.plistName) }

    /// Checks whether the helper is installed and answering, and tells the core to use it.
    func updateHelper() async {
        let status = helperService.status
        switch status {
        case .enabled:
            let client = await Task.detached { HelperClient.connect() }.value
            Privileges.helper = client
            helper = client == nil ? .notAnswering : .running
            helperHasFullDiskAccess = await Task.detached { client?.hasFullDiskAccess() }.value
        case .requiresApproval:
            Privileges.helper = nil
            helper = .needsApproval
        case .notRegistered:
            Privileges.helper = nil
            helper = .notInstalled
        case .notFound:
            // macOS also says this about a helper that was never registered.
            Privileges.helper = nil
            let plist = Bundle.main.bundleURL.appendingPathComponent("Contents/Library/LaunchDaemons/\(HelperInfo.plistName)")
            helper = FileManager.default.fileExists(atPath: plist.path) && HelperInfo.currentTeamIdentifier() != nil
                ? .notInstalled
                : .unavailable("This copy of App Archiver can't install the helper. Build it with scripts/build-app.sh and an Apple Development certificate.")
        @unknown default:
            Privileges.helper = nil
            helper = .notInstalled
        }
    }

    func installHelper() async {
        do {
            try helperService.register()
        } catch {
            // Registering can fail only because it needs approval. That's the usual first step.
            if helperService.status != .requiresApproval {
                helper = .failed(error.localizedDescription)
                return
            }
        }
        await updateHelper()
        if helper == .needsApproval { SMAppService.openSystemSettingsLoginItems() }
    }

    func removeHelper() async {
        do {
            try await helperService.unregister()
        } catch {
            helper = .failed(error.localizedDescription)
            return
        }
        await updateHelper()
    }

    static func openFullDiskAccessSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles") {
            NSWorkspace.shared.open(url)
        }
    }

    /// Opens the Full Disk Access settings and shows the helper in Finder, to drag into the list.
    static func showHelperForFullDiskAccess() {
        openFullDiskAccessSettings()
        let helper = Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/AppArchiverHelper")
        NSWorkspace.shared.activateFileViewerSelecting([helper])
    }

    static func openAppManagementSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AppBundles") {
            NSWorkspace.shared.open(url)
        }
    }

}
