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
                  (rel.attribute(forName: "TargetMode")?.stringValue ?? "Internal") == "Internal",
                  let path = rel.attribute(forName: "Target")?.stringValue,
                  path.range(of: #"^(/ppt/|\.\./ppt/)?slides/slide[1-9][0-9]*\.xml\z"#, options: .regularExpression) != nil,
                  targets[id] == nil else { throw AppleFailure.invalid }
            targets[id] = "ppt/slides/" + (path as NSString).lastPathComponent
        }
        var checkedCharts = Set<String>()
        var remaining = Set(members.keys.filter { $0.hasPrefix("ppt/slides/") && $0.hasSuffix(".xml") })
        guard remaining.count == pages.count, targets.count == pages.count else { throw AppleFailure.invalid }
        for (i, node) in order.enumerated() {
            try Task.checkCancellation()
            guard let id = (node as? XMLElement)?.attributes?.first(where: {
                $0.localName == "id" && $0.prefix?.isEmpty == false
            })?.stringValue, let path = targets[id], remaining.remove(path) != nil else { throw AppleFailure.invalid }
            let slide = try xml(path)
            let charts = try slide.nodes(forXPath: ".//*[local-name()='chart']")
            guard slide.localName == "sld", ["1", "true"].contains(slide.attribute(forName: "show")?.stringValue ?? "1"),
                  charts.count == pages[i].charts else { throw AppleFailure.unsupported }
            if !charts.isEmpty {
                try verifyCharts(charts, slide: path, checked: &checkedCharts, xml: xml)
            }
            let text = try slide.nodes(forXPath: ".//*[local-name()='t']").compactMap(\.stringValue).joined()
            try verifyTitle(pages[i], in: text)
        }
    }

    /// A drawing placeholder can survive a failed conversion even when the
    /// underlying chart did not. Follow only package-local chart relationships.
    private func verifyCharts(_ charts: [XMLNode], slide: String, checked: inout Set<String>,
                              xml: (String) throws -> XMLElement) throws {
        let rels = try xml("ppt/slides/_rels/" + (slide as NSString).lastPathComponent + ".rels")
        var targets = [String: String]()
        for case let link as XMLElement in rels.children ?? [] where link.localName == "Relationship" {
            guard link.attribute(forName: "Type")?.stringValue?.hasSuffix("/chart") == true else { continue }
            guard let id = link.attribute(forName: "Id")?.stringValue, !id.isEmpty, targets[id] == nil,
                  (link.attribute(forName: "TargetMode")?.stringValue ?? "Internal") == "Internal",
                  let path = link.attribute(forName: "Target")?.stringValue,
                  path.range(of: #"^(\.\./|/ppt/|\.\./\.\./ppt/)charts/chart[1-9][0-9]*\.xml\z"#, options: .regularExpression) != nil
            else { throw AppleFailure.invalid }
            targets[id] = "ppt/charts/" + (path as NSString).lastPathComponent
        }
        for chart in charts {
            try Task.checkCancellation()
            guard let id = (chart as? XMLElement)?.attributes?.first(where: {
                $0.localName == "id" && $0.prefix?.isEmpty == false
            })?.stringValue, let path = targets[id] else { throw AppleFailure.invalid }
            guard checked.insert(path).inserted else { continue }
            let part = try xml(path)
            let series = try part.nodes(forXPath: "./*[local-name()='chart']/*[local-name()='plotArea']/*/*[local-name()='ser']")
            guard part.localName == "chartSpace", !series.isEmpty else { throw AppleFailure.unsupported }
            for item in series {
                let values = try item.nodes(forXPath: "./*[local-name()='val' or local-name()='yVal']//*[local-name()='pt']/*[local-name()='v']")
                guard values.contains(where: { Double($0.stringValue ?? "")?.isFinite == true }) else {
                    throw AppleFailure.unsupported
                }
            }
        }
    }
}
