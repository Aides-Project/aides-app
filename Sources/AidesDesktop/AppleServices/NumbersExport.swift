import AidesCore
import Foundation
import PDFKit

/// Only whole-workbook PDF/XLSX exports take a representative sample. Nothing
/// from the sample leaves the host. CSV has its own exact rectangle check.
struct NumbersExport: Sendable {
    let samples: [NumbersCell]

    static func capture(_ book: NumbersBook) throws -> Self {
        var samples: [NumbersCell] = []
        let sheets = try NumbersBook.named(.sheet, in: book.document, ae: book.ae)
        guard !sheets.isEmpty else { throw AppleFailure.conflict }
        for (_, sheet) in sheets.prefix(4) {
            let tables = try NumbersBook.named(.table, in: sheet, ae: book.ae)
            for (_, table) in tables.prefix(3) {
                let dimensions = try book.dimensions(table)
                guard !dimensions.filtered else { throw AppleFailure.unsupported }
                let points = [NumbersAddress(column: 1, row: 1),
                              NumbersAddress(column: dimensions.headerColumns + 1, row: dimensions.headerRows + 1)]
                for point in points.prefix(points[0] == points[1] ? 1 : 2) {
                    let cell = try book.cell(point, in: table)
                    if cell.value != .empty { samples.append(cell) }
                }
            }
        }
        return Self(samples: samples)
    }

    func verify(_ data: Data, as format: AEExport) throws {
        switch format {
        case .pdf:
            guard let pdf = PDFDocument(data: data), !pdf.isLocked, pdf.pageCount > 0 else { throw AppleFailure.invalid }
            var required = Set(samples.map { Self.compact($0.display) }.filter { !$0.isEmpty })
            for index in 0..<pdf.pageCount where !required.isEmpty {
                try Task.checkCancellation()
                guard let page = pdf.page(at: index) else { throw AppleFailure.invalid }
                let text = Self.compact(page.string ?? "")
                required = required.filter { !text.contains($0) }
            }
            guard required.isEmpty else { throw AppleFailure.conflict }
        case .excel: try verifyExcel(IWorkArchive(data).members)
        default: throw AppleFailure.unsupported
        }
    }

    private static func compact(_ text: String) -> String { text.filter { !$0.isWhitespace } }

    private func xml(_ data: Data, root: String) throws -> XMLDocument {
        guard data.count <= 16 << 20, let text = String(data: data, encoding: .utf8), !text.contains("\0"),
              !text.contains("<!DOCTYPE"), !text.contains("<!ENTITY"),
              let tree = try? XMLDocument(data: data, options: [.nodeLoadExternalEntitiesNever]),
              tree.rootElement()?.localName == root else { throw AppleFailure.invalid }
        return tree
    }

    // Excel stores formulas without the leading '='. Never count the same
    // cached result as both a literal cell and a successfully exported formula.
    private struct ExcelSample: Hashable {
        let value: NumbersValue
        let formula: String?

        init(value: NumbersValue, formula: String?) {
            self.value = value
            // Normalize operator glyphs only for the bounded numeric grammar.
            // Quoted literals and other formulas must survive verbatim.
            guard let formula, formula.utf8.count <= 2048, !formula.contains("\""), !formula.contains("'") else {
                self.formula = formula
                return
            }
            let ascii = NumbersFormula.normalizedOperators(formula)
            if (try? AutomationSession.formula("=" + ascii)) != nil {
                self.formula = ascii.uppercased().filter { !$0.isWhitespace }
            } else {
                self.formula = formula
            }
        }
    }

    private func verifyExcel(_ members: [String: Data]) throws {
        guard let main = members["xl/workbook.xml"],
              !members.keys.contains(where: { $0.hasPrefix("xl/externalLinks/") || $0.hasPrefix("xl/embeddings/") }) else {
            throw AppleFailure.invalid
        }
        let workbook = try xml(main, root: "workbook")
        let sheets = try workbook.nodes(forXPath: "//*[local-name()='sheet']")
        let files = members.filter { $0.key.wholeMatch(of: /xl\/worksheets\/sheet[0-9]+\.xml/) != nil }
        guard !sheets.isEmpty, sheets.count == files.count else { throw AppleFailure.invalid }
        var shared = [String]()
        if let strings = members["xl/sharedStrings.xml"] {
            shared = try xml(strings, root: "sst").nodes(forXPath: "//*[local-name()='si']").map { $0.stringValue ?? "" }
        }
        let properties = try workbook.nodes(forXPath: "//*[local-name()='workbookPr']/@date1904")
        let epoch = ["1", "true"].contains(properties.first?.stringValue ?? "") ? 24107.0 : 25569.0
        var required = [ExcelSample: Int]()
        for sample in samples {
            let formula = sample.formula
            let expression = formula.hasPrefix("=") ? String(formula.dropFirst()) : formula
            let key = ExcelSample(value: sample.value, formula: formula.isEmpty ? nil : expression)
            required[key, default: 0] += 1
        }
        func consume(_ sample: ExcelSample) -> Bool {
            guard let count = required[sample] else { return false }
            required[sample] = count == 1 ? nil : count - 1
            return true
        }
        for file in files.values {
            try Task.checkCancellation()
            let worksheet = try xml(file, root: "worksheet")
            let cells = try worksheet.nodes(forXPath: "//*[local-name()='sheetData']/*[local-name()='row']/*[local-name()='c']")
            for case let cell as XMLElement in cells {
                if required.isEmpty { break }
                let formula = cell.children?.first(where: { $0.localName == "f" }).map { $0.stringValue ?? "" }
                let raw = cell.children?.first(where: { $0.localName == "v" })?.stringValue ?? ""
                let value: NumbersValue
                switch cell.attribute(forName: "t")?.stringValue {
                case "s":
                    guard let index = Int(raw), shared.indices.contains(index) else { throw AppleFailure.invalid }
                    value = .text(shared[index])
                case "inlineStr": value = .text(cell.stringValue ?? "")
                case "str": value = .text(raw)
                case "b" where raw == "0" || raw == "1": value = .boolean(raw == "1")
                case "d":
                    guard let date = ISO8601DateFormatter().date(from: raw) else { continue }
                    value = .date(date)
                case "n", nil:
                    guard let number = Double(raw), number.isFinite else { continue }
                    value = .number(number)
                default: continue
                }
                let sample = ExcelSample(value: value, formula: formula)
                if !consume(sample), case let .number(serial) = value {
                    // Excel can store a local wall clock as a serial day. A
                    // single number may satisfy at most one pending sample.
                    if let match = required.keys.first(where: { candidate in
                        guard case let .date(date) = candidate.value, candidate.formula == sample.formula else { return false }
                        let local = date.timeIntervalSince1970 + Double(TimeZone.current.secondsFromGMT(for: date))
                        return abs((serial - epoch) * 86400 - local) <= 0.5
                    }) { _ = consume(match) }
                }
            }
        }
        guard required.isEmpty else { throw AppleFailure.conflict }
    }
}
