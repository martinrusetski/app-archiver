import Foundation
import Security

/// Whether an app's code signature still matches its files.
public enum CodeSignature {
    /// Why macOS may refuse to open a restored copy of the app at `path`, or nil when its signature
    /// checks out, it isn't signed at all, or it's only signed ad hoc. Reads every file in the
    /// bundle, so it takes a few seconds for a big app.
    ///
    /// Files a restore writes carry com.apple.provenance, and macOS checks such an app again before
    /// opening it. An app whose files were changed after its developer signed it passes while it
    /// stays where it was installed, but its restored copy is refused as damaged. An app signed ad hoc,
    /// with no developer behind the signature, still opens when restored with a broken signature, so
    /// it isn't flagged: Wine apps such as Sikarugir and Wineskin wrappers sign themselves ad hoc and then change their files.
    public static func problem(at path: String) -> String? {
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(URL(fileURLWithPath: path) as CFURL, [], &code) == errSecSuccess,
              let code else { return nil }
        let flags = SecCSFlags(rawValue: kSecCSCheckNestedCode | kSecCSStrictValidate)
        let status = SecStaticCodeCheckValidity(code, flags, nil)
        guard status != errSecSuccess, status != errSecCSUnsigned, !isAdHoc(code) else { return nil }
        let reason = (SecCopyErrorMessageString(status, nil) as String?) ?? "error \(status)"
        return "This app's code signature doesn't match its files.\nSomething changed them after the developer signed it (\(reason)). macOS checks a restored app again before opening it and refuses one like this as damaged. Keep the original, or delete it only if you can reinstall the app."
    }

    /// Whether the app at `path` is signed ad hoc, with no developer identity.
    static func isAdHoc(at path: String) -> Bool {
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(URL(fileURLWithPath: path) as CFURL, [], &code) == errSecSuccess,
              let code else { return false }
        return isAdHoc(code)
    }

    private static func isAdHoc(_ code: SecStaticCode) -> Bool {
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let flags = (info as? [String: Any])?[kSecCodeInfoFlags as String] as? UInt32 else { return false }
        return flags & SecCodeSignatureFlags.adhoc.rawValue != 0
    }
}
