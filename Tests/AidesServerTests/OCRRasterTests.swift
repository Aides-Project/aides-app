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
