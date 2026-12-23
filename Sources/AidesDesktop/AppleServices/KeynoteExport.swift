import AidesCore
import Foundation
import PDFKit

/// Local verification only. Nothing except the verified visible page count
/// and the destination receipt is projected to the caller.
struct KeynoteExport: Sendable {
    struct Page: Sendable {
        let title: String
        let charts: Int
    }

    let pages: [Page]

    static func write(_ deck: KeynoteDocument, to output: URL, as format: AEExport) throws -> Self {
        let ae = deck.ae
        var expected = [Page]()
        for i in 1...deck.count {
            let slide = try deck.slide(i)
            if try ae.get(.skipped, of: slide).bool() {
                guard format != .powerPoint else { throw AppleFailure.unauthorized }
                continue
            }
            // PowerPoint may carry hidden slides and presenter notes regardless
            // of the print options. Never ask Keynote to emit those in PPTX.
            if format == .powerPoint, try !ae.get(.presenterNotes, of: slide).text().isEmpty {
                throw AppleFailure.unauthorized
            }
            let title = try format == .images ? "" : deck.text(slide, title: true)
            guard title.utf8.count <= 8192 else { throw AppleFailure.tooLarge }
            let charts = try format == .powerPoint ? ae.count(.chart, of: slide) : 0
            expected.append(Page(title: title, charts: charts))
        }
        guard !expected.isEmpty, try !ae.get(.modified, of: deck.doc).bool() else { throw AppleFailure.conflict }
        try ae.export(deck.doc, to: output, as: format)
        try ae.confirm(try ae.count(.slide, of: deck.doc) == deck.count && !ae.get(.modified, of: deck.doc).bool())
        try ae.finishCopy(deck.doc)
        return Self(pages: expected)
    }

    func verifyPDF(_ data: Data) throws {
        guard let pdf = PDFDocument(data: data), !pdf.isEncrypted, pdf.pageCount == pages.count else {
            throw AppleFailure.invalid
        }
        for (i, page) in pages.enumerated() {
            try Task.checkCancellation()
            guard let actual = pdf.page(at: i), !actual.bounds(for: .mediaBox).isEmpty else { throw AppleFailure.invalid }
            try verifyTitle(page, in: actual.string ?? "")
        }
    }

    private func verifyTitle(_ page: Page, in text: String) throws {
        guard text.utf8.count <= 1 << 20 else { throw AppleFailure.tooLarge }
        let expected = page.title.filter { !$0.isWhitespace }
        guard expected.isEmpty || text.filter({ !$0.isWhitespace }).contains(expected) else {
            throw AppleFailure.unsupported
        }
    }

    func verifyPowerPoint(_ data: Data) throws {
        let members = try IWorkArchive(data).members
        func xml(_ key: String) throws -> XMLElement {
            guard let data = members[key], data.count <= 16 << 20, let text = String(data: data, encoding: .utf8),
                  !text.utf8.contains(0), !text.contains("<!DOCTYPE"), !text.contains("<!ENTITY"),
                  let root = try? XMLDocument(data: data, options: [.nodeLoadExternalEntitiesNever]).rootElement()
            else { throw AppleFailure.invalid }
            return root
        }
        let presentation = try xml("ppt/presentation.xml")
        let order = try presentation.nodes(forXPath: "./*[local-name()='sldIdLst']/*[local-name()='sldId']")
        guard order.count == pages.count else { throw AppleFailure.invalid }
        let links = try xml("ppt/_rels/presentation.xml.rels")
        var targets = [String: String]()
        for node in try links.nodes(forXPath: "./*[local-name()='Relationship']") {
            guard let rel = node as? XMLElement,
                  rel.attribute(forName: "Type")?.stringValue?.hasSuffix("/slide") == true else { continue }
            guard let id = rel.attribute(forName: "Id")?.stringValue, !id.isEmpty,
                  rel.attribute(forName: "TargetMode")?.stringValue != "External",
                  let path = rel.attribute(forName: "Target")?.stringValue,
                  path.range(of: #"^(/ppt/)?slides/slide[1-9][0-9]*\.xml$"#, options: .regularExpression) != nil,
                  targets[id] == nil else { throw AppleFailure.invalid }
            targets[id] = path.hasPrefix("/") ? String(path.dropFirst()) : "ppt/" + path
        }
        var remaining = Set(members.keys.filter { $0.hasPrefix("ppt/slides/") && $0.hasSuffix(".xml") })
        guard remaining.count == pages.count, targets.count == pages.count else { throw AppleFailure.invalid }
        for (i, node) in order.enumerated() {
            try Task.checkCancellation()
            guard let id = (node as? XMLElement)?.attributes?.first(where: {
                $0.localName == "id" && $0.prefix?.isEmpty == false
            })?.stringValue, let path = targets[id], remaining.remove(path) != nil else { throw AppleFailure.invalid }
            let slide = try xml(path)
            guard slide.localName == "sld", ["1", "true"].contains(slide.attribute(forName: "show")?.stringValue ?? "1"),
                  try slide.nodes(forXPath: ".//*[local-name()='chart']").count == pages[i].charts else {
                throw AppleFailure.unsupported
            }
            let text = try slide.nodes(forXPath: ".//*[local-name()='t']").compactMap(\.stringValue).joined()
            try verifyTitle(pages[i], in: text)
        }
    }
}
