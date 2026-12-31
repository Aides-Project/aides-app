import AidesFormatSupport
import Foundation
import PDFKit

enum PDFFormat {
    static func run(_ job: FormatJob) throws -> FormatResult {
        guard job.hasSource, let params = job.params.objectValue else { throw FormatFailure.invalid }
        switch job.action {
        case "inspect":
            guard job.files.count == 1, job.extensionName == nil,
                  Set(params.keys).isSubset(of: ["pages","query"]) else { throw FormatFailure.invalid }
            return try inspect(job.files[0], params)
        case "transform":
            guard job.extensionName == "pdf", params.count == 1, let pages = params["pages"]?.arrayValue
            else { throw FormatFailure.invalid }
            return try assemble(job.files, pages)
        default: throw FormatFailure.unavailable
        }
    }

    private static func inspect(_ data: Data, _ params: [String:ComponentJSON]) throws -> FormatResult {
        let query = params["query"]?.stringValue
        if params["query"] != nil {
            guard let query, (1...256).contains(query.count), query.utf8.count <= 1024,
                  !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw FormatFailure.invalid }
        }
        let safety = PDFFormatSafety()
        let pdf = try safety.open(data)
        let selection: [Int]
        if let raw = params["pages"] {
            guard let pages = raw.arrayValue, !pages.isEmpty else { throw FormatFailure.invalid }
            guard pages.count <= 100 else { throw FormatFailure.limit }
            selection = pages.compactMap(\.intValue)
            guard Set(selection).count == pages.count else { throw FormatFailure.invalid }
        } else {
            selection = Array(1...min(pdf.pageCount, 20))
        }
        var results: [ComponentJSON] = []
        var remaining = 900 << 10
        for number in selection {
            guard (1...pdf.pageCount).contains(number), let page = pdf.page(at: number - 1)
            else { throw FormatFailure.invalid }
            try safety.check(page)
            let text = page.string ?? ""
            if let query, text.range(of: query, options: .caseInsensitive) == nil { continue }
            guard text.utf8.count <= remaining else { throw FormatFailure.limit }
            remaining -= text.utf8.count
            results.append(.object([
                "source": .number(1), "page": .number(Double(number)),
                "rotation": .number(Double((page.rotation % 360 + 360) % 360)),
                "text": .string(text), "hasText": .bool(!text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            ]))
        }
        return FormatResult(.object([
            "pageCount": .number(Double(pdf.pageCount)), "canCopy": .bool(true),
            "signed": .bool(safety.signed), "canAssemble": .bool(!safety.signed && !safety.complex),
            "pages": .array(results)
        ]))
    }
}
