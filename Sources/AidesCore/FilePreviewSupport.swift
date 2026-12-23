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

/// A remote directory entry can only offer a preview of a known, pinned file.
/// The workspace host checks the live server again before and after reading.
package enum WebDAVPreviewSupport {
    package static func strong(_ tag: String) -> Bool {
        (2...512).contains(tag.utf8.count) && tag.first == "\"" && tag.last == "\"" &&
            tag.utf8.dropFirst().dropLast().allSatisfy { $0 == 33 || (35...126).contains($0) }
    }

    package static func permits(name: String, size: Int?, tag: String) -> Bool {
        guard let limit = FilePreviewSupport.maximumBytes(for:name), let size, (0...limit).contains(size),
              strong(tag), (try? ComponentFilePin.validate(name)) != nil else { return false }
        return true
    }
}
