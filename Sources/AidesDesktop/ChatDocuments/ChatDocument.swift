import AidesCore
import Foundation

struct ChatDocument: Sendable {
    enum Body: Sendable {
        case text([String], code: Bool)
        case table([[String]])
        case inspected(ChatDocumentWorker.Format, Data)
    }

    let name: String
    let type: String
    let size: Int
    let content: Body
    let saveCSVAsText: Bool

    @concurrent static func local(_ url: URL) async throws -> Self {
        guard url.isFileURL,
              !url.path.lowercased().contains("/library/application support/aides/"),
              url.resourceValuesIfAvailable?.isAliasFile == false else { throw ChatAttachmentError.invalid }
        let ext = url.pathExtension.lowercased()
        let worker = ChatDocumentWorker.Format(rawValue: ext)
        let plain = ["txt", "md", "markdown", "csv", "json"]
        guard worker != nil || plain.contains(ext) else { throw ChatAttachmentError.invalid }
        let bytes = try ChatAttachmentFiles.read(url.lastPathComponent, in: url.deletingLastPathComponent(),
                                                 maximumBytes: worker == nil ? 2 << 20 : 8 << 20)
        try Task.checkCancellation()
        return try Self(bytes: bytes, ext: ext, name: url.lastPathComponent)
    }

    @concurrent static func from(_ download: ArtifactDownload, attachment: String?, title: String) async throws -> Self {
        let ext: String
        switch download.format {
        case .text: ext = "txt"
        case .markdown: ext = "md"
        case .csv, .json, .pdf: ext = download.format.rawValue
        default: throw ChatAttachmentError.invalid
        }
        return try Self(bytes: download.data, ext: ext, name: attachment ?? title + "." + ext)
    }

    init(bytes: Data, ext: String, name: String) throws {
        try ChatAttachmentFiles.validate(name: name)
        guard !bytes.isEmpty, bytes.count <= 8 << 20,
              !name.unicodeScalars.contains(where: { $0.properties.isBidiControl }) else {
            throw ChatAttachmentError.invalid
        }
        self.name = name
        size = bytes.count
        type = ext.uppercased()
        if let worker = ChatDocumentWorker.Format(rawValue: ext) {
            content = .inspected(worker, bytes)
            saveCSVAsText = false
            return
        }
        guard ["txt", "md", "markdown", "csv", "json"].contains(ext),
              ArtifactFormat.text.accepts(bytes), let source = String(data: bytes, encoding: .utf8) else {
            throw ChatAttachmentError.text
        }
        if ext == "csv", let rows = Self.rows(source) {
            content = .table(rows)
            saveCSVAsText = !rows.allSatisfy { $0.allSatisfy(Self.safeCell) }
        } else {
            content = .text(Self.pages(source), code: ext == "json" || ext == "csv")
            saveCSVAsText = ext == "csv"
        }
    }

    // Keep each Text layout bounded, including single-line files. A scalar
    // boundary always makes progress, even with very long combining sequences.
    static func pages(_ text: String) -> [String] {
        var remaining = text.unicodeScalars[...]
        var pages = [String]()
        while !remaining.isEmpty {
            let slice = remaining.prefix(8_192)
            var end = slice.endIndex
            if end != remaining.endIndex, let newline = slice.lastIndex(of: "\n"),
               slice.distance(from: slice.startIndex, to: newline) > 4_096 {
                end = slice.index(after: newline)
            }
            pages.append(String(remaining[..<end]))
            remaining = remaining[end...]
        }
        return pages.isEmpty ? [""] : pages
    }

    /// Parse a bounded rectangular table, treating all cells as inert text.
    /// Irregular or very large CSVs remain readable as paginated UTF-8.
    static func rows(_ text: String) -> [[String]]? {
        guard text.utf8.count <= 256 << 10 else { return nil }
        var rows = [[String]](), row = [String](), field = [UInt8]()
        var quoted = false, closed = false, skipLF = false
        func append() -> Bool {
            guard row.count < 32, field.count <= 4_096 else { return false }
            row.append(String(decoding: field, as: UTF8.self))
            field.removeAll(keepingCapacity: true)
            closed = false
            return true
        }
        func finish() -> Bool {
            guard append(), rows.first?.count ?? row.count == row.count,
                  (rows.count + 1) * row.count <= 4_096 else { return false }
            rows.append(row)
            row.removeAll(keepingCapacity: true)
            return true
        }
        for b in text.utf8.dropFirst(text.hasPrefix("\u{feff}") ? 3 : 0) {
            if skipLF { skipLF = false; if b == 10 { continue } }
            if quoted {
                if b == 34 { quoted = false; closed = true } else { field.append(b) }
            } else if b == 34 {
                if closed { field.append(b); closed = false }
                else if !field.isEmpty { return nil }
                quoted = true
            } else if b == 44 {
                guard append() else { return nil }
            } else if b == 10 || b == 13 {
                guard finish() else { return nil }
                skipLF = b == 13
            } else if closed { return nil }
            else { field.append(b) }
        }
        guard !quoted else { return nil }
        if !row.isEmpty || !field.isEmpty || closed { guard finish() else { return nil } }
        return rows.isEmpty ? nil : rows
    }

    static func safeCell(_ value: String) -> Bool {
        let normalized = value.precomposedStringWithCompatibilityMapping
        guard !normalized.unicodeScalars.contains(where: {
            CharacterSet.controlCharacters.contains($0) || $0.properties.generalCategory == .format
        }) else { return false }
        // Other regional spreadsheet defaults use a semicolon as separator.
        return normalized.split(separator: ";").allSatisfy { part in
            let text = part.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let first = text.first, "=+-@".contains(first) else { return true }
            return text.utf8.count <= 64 && Double(text)?.isFinite == true
        }
    }
}

private extension URL {
    var resourceValuesIfAvailable: URLResourceValues? {
        try? resourceValues(forKeys: [.isAliasFileKey])
    }
}
