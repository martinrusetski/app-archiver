import AppArchiverCore
import AppKit
import SwiftUI

/// Where new archives go and how they're compressed, for the review sheets.
struct DestinationSection: View {
    @Binding var destination: String?
    @Binding var compression: CompressionChoice
    /// What the files to archive take, to warn when the folder's drive may not have room.
    let neededBytes: Int64?

    var body: some View {
        Section {
            LabeledContent("Save to") {
                HStack(spacing: 8) {
                    if let destination {
                        Text(Locations.label(for: destination, markUnreachable: true))
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .frame(maxWidth: .infinity, alignment: .trailing)
                            .help(destination)
                    }
                    Button("Choose…", action: choose)
                        .help("Save somewhere else. The default folder is set in Settings.")
                        .fixedSize()
                }
            }
            Picker("Compression", selection: $compression) {
                Text("Fast (LZFSE)").tag(CompressionChoice.lzfse)
                Text("Smaller, much slower (LZMA)").tag(CompressionChoice.lzma)
            }
        } footer: {
            if let destination, let neededBytes {
                note(destination, needed: neededBytes)
            }
        }
    }

    @ViewBuilder
    private func note(_ folder: String, needed: Int64) -> some View {
        if !Self.isReachable(folder) {
            Text("This folder isn't reachable. Connect its drive or choose another folder.").foregroundStyle(.red)
        } else if let free = DiskSpace.free(at: FileManager.default.fileExists(atPath: folder) ? folder : (folder as NSString).deletingLastPathComponent) {
            if free < needed {
                Text("\(Bytes.format(free)) free. Archives are usually smaller than the \(Bytes.format(needed)) of files, but they might not fit.")
                    .foregroundStyle(.orange)
            } else {
                Text("\(Bytes.format(free)) free on \(DiskSpace.volumeName(at: folder) ?? "this volume").")
                    .foregroundStyle(.secondary)
            }
        }
    }

    /// The folder exists, or App Archiver can make it because the folder it goes in exists.
    static func isReachable(_ folder: String) -> Bool {
        FileManager.default.fileExists(atPath: folder)
            || FileManager.default.fileExists(atPath: (folder as NSString).deletingLastPathComponent)
    }

    private func choose() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.prompt = "Choose"
        panel.message = "Choose where to save archives, such as a folder on an external drive"
        if let destination { panel.directoryURL = URL(fileURLWithPath: destination) }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        destination = url.path
    }
}
