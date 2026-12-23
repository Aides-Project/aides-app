import Foundation

/// Formats understood by the host's inline preview renderer. This only
/// bounds decoding. Provider limits, permissions and version checks still apply.
package enum FilePreviewSupport {
    private static let rendered: Set<String> = ["png", "jpg", "jpeg", "pdf"]
    private static let text: Set<String> = [
        "txt", "md", "csv", "tsv", "json", "xml", "log", "yaml", "yml", "diff", "patch"
    ]
    package static let textLimit = 128 << 10
    package static let renderedLimit = 32 << 20

    package static func maximumBytes(for name: String) -> Int? {
        let ext = (name as NSString).pathExtension.lowercased()
        if rendered.contains(ext) { return renderedLimit }
        return text.contains(ext) ? textLimit : nil
    }

    package static func requiresRenderer(_ name: String) -> Bool {
        rendered.contains((name as NSString).pathExtension.lowercased())
    }

    package static func supportsText(_ name: String) -> Bool {
        text.contains((name as NSString).pathExtension.lowercased())
    }
}
