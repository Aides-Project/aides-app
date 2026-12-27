import CryptoKit
import Foundation

/// A choice on the requesting device. No URL, path or reusable file grant
/// crosses the attachment boundary. Nonempty ranges are strict, never hints.
package struct MaterialOptions: Sendable {
    package let query: String
    package let range: String
    package let pixels: Bool
    package let language: String
    private let remaining: Int
    package init(query: String, range: String = "", pixels: Bool = false, language: String = "en-US",
                 contextLength: Int? = nil, existing: [ChatFileAttachment] = []) {
        self.query = String(query.prefix(800))
        self.range = range.trimmingCharacters(in: .whitespacesAndNewlines)
        self.pixels = pixels
        self.language = language
        // Share the receiver's input and output accounting. Its exact template,
        // instructions and any other mandatory selections are checked at send.
        let used = existing.reduce(0) { total, file in
            total + (file.image == nil ? ContextPurpose.estimatedCost(file.text ?? file.entries?.joined(separator:"\n") ?? "") : 1024)
        }
        remaining = ContextPurpose.reply.inputLimit(contextLength:contextLength, local:true) -
            ContextPurpose.estimatedCost(query) - used - 960
    }

    package func previewBytes(images: Int = 0) throws -> Int {
        // Reserve framing and labels, using the non-ASCII rate for excerpts.
        let bytes = (remaining - images * 1024) * 3 / 2 - 360
        guard bytes >= 200 else { throw SelectedMaterial.narrow }
        return min(ChatFileAttachment.maximumFileBytes - 512, bytes)
    }

    func positions(maximum: Int, limit: Int) throws -> [Int] {
        guard !range.isEmpty else { return [] }
        var numbers = Set<Int>()
        for token in range.replacingOccurrences(of: "，", with: ",").split(separator: ",", omittingEmptySubsequences: false) {
            let pair = token.split(separator: "-", omittingEmptySubsequences: false)
            guard pair.count <= 2,
                  let first = Int(pair[0].trimmingCharacters(in: .whitespaces)),
                  let last = Int(pair.last!.trimmingCharacters(in: .whitespaces)),
                  first > 0, last >= first, last <= maximum, last - first < limit else { throw SelectedMaterial.rangeError }
            numbers.formUnion(first...last)
            guard numbers.count <= limit else { throw SelectedMaterial.rangeError }
        }
        return numbers.sorted()
    }
}

package struct MaterialReview: Sendable {
    package let digest: String
    package let files: [ChatFileAttachment]
    package let coverage: [String]
    package let timing: [String:Int]
}

struct MaterialDraft {
    var coverage = [String]()
    var text = [String]()
    var images = [(String, Data)]()
    var timing = [String:Int]()

    mutating func finish(name: String, bytes: Data) throws -> MaterialReview {
        try Task.checkCancellation()
        let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        let version = String(digest.prefix(12))
        let header = "Selected external material · \(version)\n" + coverage.joined(separator: "\n")
        let body = header + "\n\n" + text.joined(separator: "\n\n")
        guard body.utf8.count <= ChatFileAttachment.maximumFileBytes else { throw SelectedMaterial.narrow }
        let stem = String(name.prefix(40))
        var files = [ChatFileAttachment(name: stem + ".excerpt.txt", text: body)]
        for (location, image) in images {
            files.append(ChatFileAttachment(name: "\(stem) \(version) \(location).jpg", image: image))
        }
        try ChatFileAttachment.validate(files)
        if files.count > 1 {
            let group = UUID()
            for index in files.indices { files[index].reviewGroup = group }
        }
        return .init(digest: digest, files: files, coverage: coverage, timing: timing)
    }
}

package enum SelectedMaterial {
    static let rangeError = StorageError("Invalid or excessive range. Choose a shorter range within the file.")
    static let narrow = StorageError("The selection is too long. Select fewer pages, lines or a shorter time range.")
    static let unsupported = StorageError("Use a PDF, a UTF-8 text export, or a connected format reader.")
    static let textFormats: Set<String> = ["txt", "md", "csv", "tsv", "markdown", "log", "json", "jsonl", "rst"]
    static func ms(_ start: Date) -> Int { Int(Date().timeIntervalSince(start) * 1000) }

    package static func needsReview(_ url: URL) throws -> Bool {
        let ext = url.pathExtension.lowercased()
        guard try ChatFileSnapshot.checked(url).isRegularFile == true else { return false }
        if ext == "pdf" || ext == "srt" || ext == "vtt" || ChatImageSnapshot.supports(url) { return true }
        return (try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0) > ChatFileAttachment.maximumFileBytes
    }

    package static func read(_ url: URL, options: MaterialOptions) async throws -> MaterialReview {
        try Task.checkCancellation()
        let ext = url.pathExtension.lowercased()
        let image = ChatImageSnapshot.supports(url)
        guard image || ["pdf","srt","vtt"].contains(ext) || textFormats.contains(ext) else { throw unsupported }
        let start = Date()
        let data = try ChatFileSnapshot.data(url, limit: ext == "pdf" || image ? 32 << 20 : 4 << 20)
        let elapsed = ms(start)
        var draft: MaterialDraft
        switch ext {
        case "pdf": draft = try DocumentPages.excerpt(data, options)
        case "srt","vtt": draft = try MaterialCue.subtitles(data,vtt:ext == "vtt",options:options)
        default: draft = try image ? picture(data,options) : lines(data,options)
        }
        draft.timing["read"] = elapsed
        return try draft.finish(name: url.lastPathComponent, bytes: data)
    }
}
