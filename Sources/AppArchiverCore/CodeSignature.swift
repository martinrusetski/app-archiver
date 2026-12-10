import Foundation
import Security

/// Whether an app's code signature still matches its files.
public enum CodeSignature {
    /// Why macOS may refuse to open a restored copy of the app at `path`, or nil when its signature
    /// checks out or it isn't signed at all. Reads every file in the bundle, so it takes a few
    /// seconds for a big app.
    ///
    /// Files a restore writes carry com.apple.provenance, and macOS checks such an app again before
    /// opening it. An app whose files were changed after it was signed passes while it stays where it
    /// was installed, but its restored copy is refused as damaged.
    public static func problem(at path: String) -> String? {
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(URL(fileURLWithPath: path) as CFURL, [], &code) == errSecSuccess,
              let code else { return nil }
        let flags = SecCSFlags(rawValue: kSecCSCheckNestedCode | kSecCSStrictValidate)
        let status = SecStaticCodeCheckValidity(code, flags, nil)
        guard status != errSecSuccess, status != errSecCSUnsigned else { return nil }
        let reason = (SecCopyErrorMessageString(status, nil) as String?) ?? "error \(status)"
        return "This app's code signature doesn't match its files (\(reason)): something changed them after the developer signed it. macOS checks a restored app again before opening it and refuses one like this as damaged. Keep the original, or delete it only if you can reinstall the app."
    }
}
