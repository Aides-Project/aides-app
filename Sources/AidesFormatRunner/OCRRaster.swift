import AidesFormatSupport
import CoreGraphics
import Foundation
import PDFKit

/// The PDF never crosses back into Vision's process. Only one bounded plane
/// of white-backed, uncompressed gray samples leaves the document sandbox.
enum OCRRaster {
    static func run(_ job: FormatJob) throws -> FormatResult {
        guard job.action == "render", job.hasSource, job.files.count == 1,
              job.extensionName == nil, job.params.objectValue?.count == 1,
              let number = job.params["page"]?.intValue, number > 0
        else { throw FormatFailure.invalid }
        let safety = PDFFormatSafety()
        let pdf = try safety.open(job.files[0])
        guard number <= pdf.pageCount, let page = pdf.page(at: number - 1),
              let source = page.pageRef else { throw FormatFailure.invalid }
        try safety.check(page)
        guard (page.string ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { throw FormatFailure.denied }

        let box = source.getBoxRect(.cropBox)
        let rotated = !source.rotationAngle.isMultiple(of: 180)
        let oriented = rotated ? CGSize(width: box.height, height: box.width) : box.size
        let scale = min(3, 2048 / max(oriented.width, oriented.height))
        let width = max(1, Int(oriented.width * scale))
        let height = max(1, Int(oriented.height * scale))
        guard width <= 2048, height <= 2048,
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(),
                                      bitmapInfo: CGImageAlphaInfo.none.rawValue)
        else { throw FormatFailure.failed }
        let bounds = CGRect(x: 0, y: 0, width: width, height: height)
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(bounds)
        // The PDF transform can leave smaller pages at native size. Apply
        // rotation and crop in points, then fill the exact integer raster.
        context.scaleBy(x: bounds.width / oriented.width, y: bounds.height / oriented.height)
        context.concatenate(source.getDrawingTransform(.cropBox, rect: CGRect(origin: .zero, size: oriented),
                                                       rotate: 0, preserveAspectRatio: true))
        context.drawPDFPage(source)
        context.flush()
        guard let pixels = context.data else { throw FormatFailure.failed }
        return FormatResult(.object(["page": .number(Double(number)), "width": .number(Double(width)),
                                     "height": .number(Double(height))]),
                            bytes: Data(bytes: pixels, count: width * height))
    }
}
