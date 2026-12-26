import AppKit
import UniformTypeIdentifiers

/// Only typed client choices reach the save panel, never an extension,
/// path or UTI supplied by a model or by a component.
struct ReadingExport {
    let basename: String
    let suffix: String
    let scope: String

    var filename: String { basename + "." + suffix }
    var type: UTType {
        switch suffix {
        case "png": .png
        case "csv": .commaSeparatedText
        case "txt": .plainText
        default: UTType(filenameExtension: suffix, conformingTo: .data) ?? .data
        }
    }

    func accepts(_ url: URL) -> Bool {
        url.isFileURL && url.pathExtension.lowercased() == suffix && !url.hasDirectoryPath
    }

    @MainActor func panel() -> NSSavePanel {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [type]
        panel.nameFieldStringValue = filename
        panel.allowsOtherFileTypes = false
        panel.isExtensionHidden = false
        panel.canSelectHiddenExtension = false
        panel.message = scope + "\n" + L10n.text("Choose a new file on this Mac. Existing files will be kept.")
        return panel
    }
}
