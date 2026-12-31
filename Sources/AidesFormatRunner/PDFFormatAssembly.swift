import AidesFormatSupport
import Foundation
import PDFKit

extension PDFFormat {
    private struct Selection {
        let source: Int
        let page: Int
        let rotate: Int

        init(_ item: ComponentJSON, documents: Int) throws {
            guard let object = item.objectValue, Set(object.keys).isSubset(of: ["source","page","rotate"]),
                  let source = item["source"]?.intValue, (1...documents).contains(source),
                  let page = item["page"]?.intValue, (1...500).contains(page),
                  let rotate = (item["rotate"] ?? .number(0)).intValue, [0,90,180,270].contains(rotate)
            else { throw FormatFailure.invalid }
            self.source = source
            self.page = page
            self.rotate = rotate
        }
    }

    static func assemble(_ files: [Data], _ raw: [ComponentJSON]) throws -> FormatResult {
        guard !raw.isEmpty, !files.isEmpty else { throw FormatFailure.invalid }
        guard raw.count <= 500 else { throw FormatFailure.limit }
        let selections = try raw.map { try Selection($0, documents: files.count) }
        var used: [Int:Set<Int>] = [:]
        for selection in selections {
            guard used[selection.source, default: []].insert(selection.page).inserted else { throw FormatFailure.invalid }
        }
        guard used.count == files.count else { throw FormatFailure.invalid }

        // Check every source before assembling the first page. Keep the PDFKit
        // backing documents alive throughout serialization and readback.
        let safety = PDFFormatSafety()
        var total = 0
        let documents = try files.enumerated().map { index, bytes in
            let doc = try safety.open(bytes)
            guard !safety.signed, !safety.complex else { throw FormatFailure.denied }
            total += doc.pageCount
            guard total <= 500 else { throw FormatFailure.limit }
            guard let last = used[index + 1]?.max(), last <= doc.pageCount else { throw FormatFailure.invalid }
            return doc
        }
        let output = PDFDocument()
        var mapping: [ComponentJSON] = []
        var checks: [PageCheck] = []
        for selected in selections {
            try autoreleasepool {
                guard let page = documents[selected.source - 1].page(at: selected.page - 1)
                else { throw FormatFailure.invalid }
                try safety.check(page)
                let rotation = ((page.rotation % 360) + 360 + selected.rotate) % 360
                checks.append(try PageCheck(page, rotation: rotation))
                guard let copy = page.copy() as? PDFPage else { throw FormatFailure.failed }
                copy.rotation = rotation
                output.insert(copy, at: output.pageCount)
                mapping.append(.object(["source": .number(Double(selected.source)),
                                        "page": .number(Double(selected.page)), "rotation": .number(Double(rotation))]))
            }
        }
        return try withExtendedLifetime(documents) {
            guard let bytes = output.dataRepresentation() else { throw FormatFailure.failed }
            guard bytes.count <= 32 << 20 else { throw FormatFailure.limit }
            let validator = PDFFormatSafety()
            let reopened = try validator.open(bytes)
            guard reopened.pageCount == checks.count, !validator.complex, !validator.signed else { throw FormatFailure.failed }
            for (index, expected) in checks.enumerated() {
                try autoreleasepool {
                    guard let page = reopened.page(at: index) else { throw FormatFailure.failed }
                    try validator.check(page)
                    try expected.verify(page)
                }
            }
            return FormatResult(.object(["pageCount": .number(Double(checks.count)), "pages": .array(mapping)]), bytes: bytes)
        }
    }

    /// Check rotation independently from a small, unrotated raster. Comparing
    /// text alone misses dropped or reordered scan pages with no text layer.
    private struct PageCheck {
        let rotation: Int
        let media: CGRect
        let crop: CGRect
        let text: String
        let pixels: Data

        init(_ page: PDFPage, rotation: Int) throws {
            guard let ref = page.pageRef else { throw FormatFailure.failed }
            self.rotation = rotation
            media = ref.getBoxRect(.mediaBox)
            crop = ref.getBoxRect(.cropBox)
            text = page.string ?? ""
            pixels = try Self.render(ref, crop)
        }

        func verify(_ page: PDFPage) throws {
            guard (page.rotation % 360 + 360) % 360 == rotation,
                  let ref = page.pageRef, ref.getBoxRect(.mediaBox) == media, ref.getBoxRect(.cropBox) == crop,
                  (page.string ?? "") == text else { throw FormatFailure.failed }
            let actual = try Self.render(ref, crop)
            // Quartz may re-encode images and re-subset fonts. Allow small
            // antialiasing differences, reject visibly changed page content.
            let difference = zip(actual, pixels).reduce(0) { $0 + abs(Int($1.0) - Int($1.1)) }
            guard difference <= pixels.count * 2 else { throw FormatFailure.failed }
        }

        private static func render(_ page: CGPDFPage, _ crop: CGRect) throws -> Data {
            let edge = 128
            guard let context = CGContext(data: nil, width: edge, height: edge, bitsPerComponent: 8,
                                          bytesPerRow: edge, space: CGColorSpaceCreateDeviceGray(),
                                          bitmapInfo: CGImageAlphaInfo.none.rawValue) else { throw FormatFailure.failed }
            context.setFillColor(gray: 1, alpha: 1)
            context.fill(CGRect(x: 0, y: 0, width: edge, height: edge))
            context.scaleBy(x: CGFloat(edge) / crop.width, y: CGFloat(edge) / crop.height)
            context.translateBy(x: -crop.minX, y: -crop.minY)
            context.drawPDFPage(page)
            context.flush()
            guard let data = context.data else { throw FormatFailure.failed }
            return Data(bytes: data, count: edge * edge)
        }
    }
}
