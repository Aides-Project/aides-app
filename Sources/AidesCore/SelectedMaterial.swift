import CryptoKit
import Foundation

/// The same file can be reviewed again with a corrected local selection.
package struct MaterialSelectionError: LocalizedError, Sendable {
    package let errorDescription: String?
    package init(_ message: String) { errorDescription = message }
}

/// A choice on the requesting device. No URL, path or reusable file grant
/// crosses the attachment boundary. Nonempty ranges are strict, never hints.
package struct MaterialOptions: Sendable {
    package enum Stage: Sendable { case image, text, captions, speech, frames }
    package var progress: @Sendable (Stage) -> Void = { _ in }
    /// Local search terms entered in the file picker. The message itself is
    /// never passed to a reader. Only its estimated cost affects the budget.
    package let query: String
    package let range: String
    package let pixels: Bool
    let tableIDs: String
    let wholeImage: Bool
    let sampleRecording: Bool
    package let language: String
    private let remaining: Int
    package init(query: String, range: String = "", pixels: Bool = false, language: String = "en-US",
                 contextLength: Int? = nil, existing: [ChatFileAttachment] = [], draftCost: Int? = nil,
                 tableIDs: String = "", wholeImage: Bool = false, sampleRecording: Bool = false) {
        self.range = range.trimmingCharacters(in: .whitespacesAndNewlines)
        self.query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        self.tableIDs = tableIDs.trimmingCharacters(in: .whitespacesAndNewlines)
        self.wholeImage = wholeImage
        self.sampleRecording = sampleRecording
        self.pixels = pixels
        self.language = language
        // Share the receiver's input and output accounting. Its exact template,
        // instructions and any other mandatory selections are checked at send.
        let used = existing.reduce(0) { total, file in
            total + (file.image == nil ? ContextPurpose.estimatedCost(file.text ?? file.entries?.joined(separator:"\n") ?? "") : 1024)
        }
        remaining = ContextPurpose.reply.inputLimit(contextLength:contextLength, local:true) -
            max(0, draftCost ?? ContextPurpose.estimatedCost("")) - used - 960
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

    package func validate(for kind: SelectedMaterial.Kind) throws {
        switch kind {
        case .pdf, .text, .subtitles:
            guard !range.isEmpty || !query.isEmpty else {
                throw MaterialSelectionError("Enter a range or search terms.")
            }
            guard range.isEmpty || query.isEmpty else {
                throw MaterialSelectionError("Clear the search terms to use the range, or clear the range to search.")
            }
            guard query.count <= 800 else {
                throw MaterialSelectionError("Enter up to 800 characters to search this file.")
            }
        case .audio, .video:
            guard range.isEmpty == sampleRecording else {
                throw MaterialSelectionError("Enter a time or select sampling, but not both.")
            }
        case .image:
            guard [wholeImage, !range.isEmpty, !tableIDs.isEmpty].count(where: { $0 }) == 1 else {
                throw MaterialSelectionError("Choose one option for this image. Enter a region, enter table IDs, or select the whole image.")
            }
            if !tableIDs.isEmpty {
                guard !pixels else { throw MaterialSelectionError("Table IDs require recognized text only.") }
                _ = try SelectedMaterial.identifiers(tableIDs)
            }
        }
    }
}

package struct MaterialReview: Sendable {
    package enum Notice: Sendable { case shortened, noVoice, noText }
    package let notice: Notice?
    package let digest: String
    package let files: [ChatFileAttachment]
    package let coverage: [String]
    package let timing: [String:Int]
    /// Local review only. Never persisted in an attachment or sent.
    package let locations: [String]
}

struct MaterialDraft {
    var notice: MaterialReview.Notice?
    var coverage = [String]()
    var text = [String]()
    var images = [(String, Data)]()
    var timing = [String:Int]()
    var locations = [String]()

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
        return .init(notice:notice,digest: digest, files: files, coverage: coverage, timing: timing, locations: locations)
    }
}

package enum SelectedMaterial {
    package enum Kind { case pdf, text, image, subtitles, audio, video }

    package static func kind(_ url: URL) -> Kind {
        let ext = url.pathExtension.lowercased()
        if ext == "pdf" { return .pdf }
        if ext == "srt" || ext == "vtt" { return .subtitles }
        if MaterialMedia.video.contains(ext) { return .video }
        if MaterialMedia.audio.contains(ext) { return .audio }
        return ChatImageSnapshot.supports(url) ? .image : .text
    }

    static let rangeError = MaterialSelectionError("Invalid or excessive range. Choose a shorter range within the file.")
    static let narrow = StorageError("The selection is too long. Select fewer pages, lines or a shorter time range.")
    static let unsupported = StorageError("Use a PDF, a UTF-8 text export, or a connected format reader.")
    static let textFormats: Set<String> = ["txt", "md", "csv", "tsv", "markdown", "log", "json", "jsonl", "rst"]
    static func ms(_ start: Date) -> Int { Int(Date().timeIntervalSince(start) * 1000) }

    package static func needsReview(_ url: URL) throws -> Bool {
        guard try ChatFileSnapshot.checked(url).isRegularFile == true else { return false }
        if kind(url) != .text { return true }
        return (try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0) > ChatFileAttachment.maximumFileBytes
    }

    package static func read(_ url: URL, options: MaterialOptions) async throws -> MaterialReview {
        try Task.checkCancellation()
        let ext = url.pathExtension.lowercased()
        let type = kind(url)
        try options.validate(for: type)
        guard type != .text || textFormats.contains(ext) else { throw unsupported }
        let start = Date()
        let limit: Int = switch type {
        case .image,.pdf: 32 << 20
        case .audio,.video: 128 << 20
        case .subtitles,.text: 4 << 20
        }
        let data = try ChatFileSnapshot.data(url, limit: limit)
        let elapsed = ms(start)
        switch type {
        case .image: options.progress(.image)
        case .text,.pdf: options.progress(.text)
        case .subtitles: options.progress(.captions)
        default: break
        }
        var draft: MaterialDraft
        switch type {
        case .pdf: draft = try DocumentPages.excerpt(data, options)
        case .subtitles: draft = try MaterialCue.subtitles(data,vtt:ext == "vtt",options:options)
        case .audio,.video: draft = try await MaterialMedia.read(data,ext:ext,options:options)
        case .image: draft = try picture(data,options)
        case .text: draft = try lines(data,options)
        }
        draft.timing["read"] = elapsed
        return try draft.finish(name: url.lastPathComponent, bytes: data)
    }
}
