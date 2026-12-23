import AidesCore
import Foundation
import PDFKit

/// Shared iWork validation checks the file structure first. Also compare
/// representative text (and PDF pagination) before publishing a Pages export.
/// Samples stay inside the desktop process and are never sent to the caller.
struct PagesExport: Sendable {
    let format: AEExport
    let pages: Int
    private let samples: [String]

    init(format: AEExport, pages: Int, text: String?) {
        self.format = format
        self.pages = pages
        // Never require a single sample to cross a paragraph, page or
        // chapter boundary. Pagination can split adjacent short headings.
        let paragraphs = (text ?? "").split(whereSeparator: \.isNewline)
        let first = paragraphs.lazy.map { Self.normalized(String($0)) }.first { !$0.isEmpty }
        let last = paragraphs.reversed().lazy.map { Self.normalized(String($0)) }.first { !$0.isEmpty }
        samples = [first.map { String($0.prefix(16)) }, last.map { String($0.suffix(16)) }].compactMap { $0 }
    }

    private static func normalized(_ text: String) -> String {
        text.precomposedStringWithCompatibilityMapping.filter { $0.isLetter || $0.isNumber }
    }

    func verify(_ data: Data) throws {
        try Task.checkCancellation()
        var pending = Set(samples)
        func compare(_ text: String) throws {
            guard text.utf8.count <= 16 << 20 else { throw AppleFailure.tooLarge }
            let content = Self.normalized(text)
            pending = pending.filter { !content.contains($0) }
        }
        switch format {
        case .pdf:
            guard pages > 0, let pdf = PDFDocument(data: data), !pdf.isEncrypted,
                  pdf.pageCount == pages, pages <= 5000 else { throw AppleFailure.conflict }
            // Prefer the edges, stop once both samples have been found.
            for offset in 0..<min(pages, 128) where !pending.isEmpty {
                try Task.checkCancellation()
                let index = offset.isMultiple(of: 2) ? offset / 2 : pages - 1 - offset / 2
                guard let page = pdf.page(at: index) else { throw AppleFailure.conflict }
                try compare(page.string ?? "")
            }
        case .word:
            let members = try IWorkArchive(data).members
            guard !members.keys.contains(where: { $0.lowercased().hasPrefix("word/comments") }) else {
                throw AppleFailure.unauthorized
            }
            guard let body = members["word/document.xml"] else { throw AppleFailure.invalid }
            try compare(Self.content(body, word: true))
        case .epub:
            let archive = try IWorkArchive(data)
            var seen = false
            for (name, body) in archive.members where name.hasSuffix(".xhtml") || name.hasSuffix(".html") {
                try Task.checkCancellation()
                try compare(Self.content(body, word: false))
                seen = true
                if pending.isEmpty { break }
            }
            guard seen else { throw AppleFailure.invalid }
        default: throw AppleFailure.unsupported
        }
        guard pending.isEmpty else { throw AppleFailure.conflict }
    }

    private static func content(_ data: Data, word: Bool) throws -> String {
        guard data.count <= 16 << 20, let xml = String(data: data, encoding: .utf8),
              !xml.contains("<!ENTITY"), !xml.replacingOccurrences(of: "<!DOCTYPE html>", with: "").contains("<!DOCTYPE"),
              let doc = try? XMLDocument(data: data, options: [.nodeLoadExternalEntitiesNever]),
              doc.rootElement()?.localName == (word ? "document" : "html"),
              let body = try doc.nodes(forXPath: "/*/*[local-name()='body']").first else { throw AppleFailure.invalid }
        let path: String
        if word {
            // Only WordprocessingML text runs count. In particular, a moved
            // or hidden passage must not verify a missing body paragraph.
            guard let namespace = doc.rootElement()?.uri,
                  ["http://schemas.openxmlformats.org/wordprocessingml/2006/main",
                   "http://purl.oclc.org/ooxml/wordprocessingml/main"].contains(namespace),
                  body.uri == namespace else { throw AppleFailure.invalid }
            path = """
                .//*[local-name()='r'
                    and not(ancestor::*[local-name()='del' or local-name()='moveFrom'])
                    and not(*[local-name()='rPr']/*[local-name()='vanish' or local-name()='webHidden'
                        or local-name()='specVanish'][not(@*[local-name()='val' and (.='false' or .='0' or .='off')])])]
                    /*[local-name()='t']
                """
            return try body.nodes(forXPath: path).filter { $0.uri == namespace && $0.parent?.uri == namespace }
                .compactMap(\.stringValue).joined()
        } else {
            // A table of contents can still mention text lost from a chapter.
            path = """
                .//text()[not(ancestor::*[@hidden or local-name()='nav' or local-name()='template'
                    or local-name()='script' or local-name()='style'])]
                """
        }
        return try body.nodes(forXPath: path).compactMap(\.stringValue).joined()
    }
}
