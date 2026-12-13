// The program inside the shortcuts App Archiver leaves where archived apps were. It opens App
// Archiver at the app's archive and quits.
import AppKit

let appArchiverID = "com.martinrusetski.apparchiver"
let bundle = Bundle.main
let values = bundle.object(forInfoDictionaryKey: "AppArchiverShortcut") as? [String: Any] ?? [:]
let name = (bundle.object(forInfoDictionaryKey: "CFBundleName") as? String) ?? bundle.bundleURL.deletingPathExtension().lastPathComponent

var components = URLComponents()
components.scheme = "apparchiver"
components.host = "restore"
components.queryItems = [
    URLQueryItem(name: "id", value: values["ArchiveID"] as? String),
    URLQueryItem(name: "archive", value: values["ArchivePath"] as? String),
    URLQueryItem(name: "shortcut", value: bundle.bundlePath),
].filter { $0.value != nil }

func fail(_ message: String) -> Never {
    let application = NSApplication.shared
    application.setActivationPolicy(.accessory)
    application.activate()
    let alert = NSAlert()
    alert.messageText = "\(name) is archived"
    alert.informativeText = message
    alert.runModal()
    exit(1)
}

guard let url = components.url else { fail("This shortcut is damaged.") }
// The copy that's running, then the one macOS opens these links with. An older copy elsewhere
// may not know the link.
let running = NSRunningApplication.runningApplications(withBundleIdentifier: appArchiverID).first?.bundleURL
guard let app = running ?? NSWorkspace.shared.urlForApplication(toOpen: url)
        ?? NSWorkspace.shared.urlForApplication(withBundleIdentifier: appArchiverID) else {
    fail("App Archiver restores it, but App Archiver isn't on this Mac.")
}
let configuration = NSWorkspace.OpenConfiguration()
configuration.activates = true
NSWorkspace.shared.open([url], withApplicationAt: app, configuration: configuration) { _, error in
    DispatchQueue.main.async {
        if let error { fail("App Archiver didn't open: \(error.localizedDescription)") }
        exit(0)
    }
}
dispatchMain()
