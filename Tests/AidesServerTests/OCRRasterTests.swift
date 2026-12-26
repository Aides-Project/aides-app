#if DEBUG
import AidesCore
import CoreText
import Foundation
import PDFKit
import Testing
@testable import AidesServer

private final class OCRTestBundle {}
let ocrBin = Bundle(for: OCRTestBundle.self).bundleURL.deletingLastPathComponent()

// The second page contains only an image. A text extraction fallback cannot
// produce the expected words. The first page has a real, different text layer.
func ocrFixture(options: CFDictionary? = nil) throws -> Data {
    let bytes = NSMutableData()
    let sink = try #require(CGDataConsumer(data: bytes))
    var box = CGRect(x: 0, y: 0, width: 800, height: 320)
    let pdf = try #require(CGContext(consumer: sink, mediaBox: &box, options))
    let raster = try #require(CGContext(data: nil, width: 800, height: 320, bitsPerComponent: 8,
                                        bytesPerRow: 800, space: CGColorSpaceCreateDeviceGray(),
                                        bitmapInfo: CGImageAlphaInfo.none.rawValue))
    func draw(_ text: String, in context: CGContext) {
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(box)
        context.setFillColor(gray: 0, alpha: 1)
        context.textPosition = CGPoint(x: 40, y: 130)
        let font = CTFontCreateWithName("Helvetica-Bold" as CFString, 68, nil)
        let label = NSAttributedString(string: text, attributes: [.init(kCTFontAttributeName as String): font])
        CTLineDraw(CTLineCreateWithAttributedString(label), context)
    }
    pdf.beginPDFPage(nil)
    draw("Text layer", in: pdf)
    pdf.endPDFPage()
    draw("AIDES REPORT", in: raster)
    pdf.beginPDFPage(nil)
    pdf.draw(try #require(raster.makeImage()), in: box)
    pdf.endPDFPage()
    pdf.beginPDFPage(nil)
    pdf.endPDFPage()
    pdf.closePDF()
    return bytes as Data
}

struct OCRRasterTests {
    private func raster(_ bytes: Data, page: Int) async throws -> FormatInvocation.Output {
        let job = FormatInvocation(ocrHandle: Host.token(), page: page)
        return try await job.run([bytes], directory: ocrBin, check: {})
    }

    @Test func fillsRotatedOffsetCropAtExactPixelSize() async throws {
        // The page is black only inside the crop. A white upper-left quarter
        // distinguishes clockwise from counterclockwise and upside-down pages.
        func scan(_ width: Int, _ height: Int, rotation: Int, marked: Bool) throws -> Data {
            let bytes = NSMutableData()
            let sink = try #require(CGDataConsumer(data: bytes))
            var media = CGRect(x: 0, y: 0, width: width + 40, height: height + 50)
            let crop = CGRect(x: 11, y: 23, width: width, height: height)
            let pdf = try #require(CGContext(consumer: sink, mediaBox: &media, nil))
            pdf.beginPDFPage(nil)
            pdf.setFillColor(gray: 0, alpha: 1)
            pdf.fill(crop)
            if marked {
                pdf.setFillColor(gray: 1, alpha: 1)
                pdf.fill(CGRect(x: crop.minX, y: crop.midY, width: crop.width / 2, height: crop.height / 2))
            }
            pdf.endPDFPage()
            pdf.closePDF()
            let document = try #require(PDFDocument(data: bytes as Data))
            let page = try #require(document.page(at: 0))
            page.setBounds(crop, for: .cropBox)
            page.rotation = rotation
            return try #require(document.dataRepresentation())
        }

        for (w, h, width, height) in [(800, 320, 2048, 819), (120, 170, 360, 510), (2200, 1100, 2048, 1024)] {
            let result = try await raster(scan(w, h, rotation: 0, marked: false), page: 1)
            #expect(result.result == .object(["page": .int(1), "width": .int(width), "height": .int(height)]))
            #expect(result.bytes == Data(repeating: 0, count: width * height))
        }
        for angle in [0, 90, 180, 270] {
            let (width, height) = angle.isMultiple(of: 180) ? (360, 510) : (510, 360)
            let result = try await raster(scan(120, 170, rotation: angle, marked: true), page: 1)
            #expect(result.result == .object(["page": .int(1), "width": .int(width), "height": .int(height)]))
            var expected = Data(repeating: 0, count: width * height)
            let left = angle == 0 || angle == 270 ? 0 : width / 2
            let top = angle < 180 ? 0 : height / 2
            let white = Data(repeating: 255, count: width / 2)
            for row in top..<(top + height / 2) {
                let start = row * width + left
                expected.replaceSubrange(start..<(start + white.count), with: white)
            }
            #expect(result.bytes == expected, "rotation \(angle)")
        }
    }

    @Test func acceptsOnlySelectedImagePageInsideSandbox() async throws {
        #expect(throws: ComponentAdapterError.unavailable) {
            try FormatInvocation(profile: "ocr-raster", action: "render", input: .object([:]))
        }
        let source = try ocrFixture()
        let output = try await raster(source, page: 2)
        #expect(output.result == .object(["page": .int(2), "width": .int(2048), "height": .int(819)]))
        #expect(output.bytes.count == 2048 * 819)
        #expect(output.bytes.min() == 0 && output.bytes.max() == 255)
        await #expect(throws: ComponentAdapterError.denied) { try await raster(source, page: 1) }
        for page in [0, 4] {
            await #expect(throws: ComponentAdapterError.invalid) { try await raster(source, page: page) }
        }
        await #expect(throws: ComponentAdapterError.invalid) { try await raster(source.dropLast(10), page: 2) }
    }

    @Test func refusesLockedAndCopyRestrictedScans() async throws {
        let locked = try ocrFixture(options: [kCGPDFContextOwnerPassword: "owner",
                                              kCGPDFContextUserPassword: "synthetic"] as CFDictionary)
        let restricted = try ocrFixture(options: [kCGPDFContextOwnerPassword: "owner",
                                                  kCGPDFContextAllowsCopying: false] as CFDictionary)
        let document = try #require(PDFDocument(data: restricted))
        #expect(!document.isLocked && !document.allowsCopying)
        for file in [locked, restricted] {
            await #expect(throws: ComponentAdapterError.denied) { try await raster(file, page: 2) }
        }
    }
}
#endif
