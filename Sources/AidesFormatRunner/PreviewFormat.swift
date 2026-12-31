import AidesFormatSupport
import CoreGraphics
import Foundation
import ImageIO
import PDFKit

/// Only the isolated format worker opens untrusted images and PDFs. The
/// receiving client gets a fixed-layout RGBX bitmap, never a document parser,
/// a color profile, metadata, actions, links or a compressed image.
enum PreviewFormat {
    static let edge = 288

    static func run(_ job: FormatJob) throws -> FormatResult {
        guard job.action == "inspect", job.hasSource, job.files.count == 1,
              let type = job.params["type"]?.stringValue, let page = job.params["page"]?.intValue,
              job.params.objectValue?.count == 2, page > 0 else { throw FormatFailure.invalid }
        let bytes = job.files[0]
        switch type {
        case "pdf":
            guard bytes.starts(with: "%PDF-".utf8), let provider = CGDataProvider(data: bytes as CFData),
                  let pdf = CGPDFDocument(provider), !pdf.isEncrypted, pdf.isUnlocked else { throw FormatFailure.invalid }
            let count = pdf.numberOfPages
            guard (1...500).contains(count) else { throw FormatFailure.limit }
            guard page <= count, let source = pdf.page(at:page) else { throw FormatFailure.invalid }
            let box = source.getBoxRect(.cropBox)
            guard box.minX.isFinite, box.minY.isFinite,
                  (1...20_000).contains(box.width), (1...20_000).contains(box.height),
                  source.rotationAngle.isMultiple(of:90) else { throw FormatFailure.invalid }
            let rotated = !source.rotationAngle.isMultiple(of:180)
            return try draw(size: rotated ? CGSize(width:box.height,height:box.width) : box.size,
                            page:page, pages:count) { context, bounds in
                context.concatenate(source.getDrawingTransform(.cropBox, rect:bounds, rotate:0, preserveAspectRatio:true))
                context.drawPDFPage(source)
            }
        case "png", "jpeg":
            let png = type == "png"
            guard page == 1, bytes.starts(with: png ? [137,80,78,71,13,10,26,10] : [255,216,255]),
                  let source = CGImageSourceCreateWithData(bytes as CFData, nil),
                  CGImageSourceGetType(source) as String? == (png ? "public.png" : "public.jpeg"),
                  CGImageSourceGetCount(source) == 1, CGImageSourceGetStatus(source) == .statusComplete,
                  let properties = CGImageSourceCopyPropertiesAtIndex(source,0,nil) as? [CFString:Any],
                  let width = properties[kCGImagePropertyPixelWidth] as? Int,
                  let height = properties[kCGImagePropertyPixelHeight] as? Int else { throw FormatFailure.invalid }
            guard (1...12_000).contains(width), (1...12_000).contains(height),
                  width * height <= 24_000_000 else { throw FormatFailure.limit }
            guard let image = CGImageSourceCreateThumbnailAtIndex(source,0,[
                kCGImageSourceCreateThumbnailFromImageAlways:true,
                kCGImageSourceCreateThumbnailWithTransform:true,
                kCGImageSourceThumbnailMaxPixelSize:edge
            ] as CFDictionary), image.width <= edge, image.height <= edge,
            CGImageSourceGetStatusAtIndex(source,0) == .statusComplete else { throw FormatFailure.invalid }
            return try draw(size: CGSize(width:image.width, height:image.height), page:1, pages:1) {
                $0.draw(image, in:$1)
            }
        default: throw FormatFailure.invalid
        }
    }

    /// A separate local-only job, never selectable through FormatRegistration.
    /// The larger raster belongs in the binary body, not the JSON header.
    static func chatPage(_ job: FormatJob) throws -> FormatResult {
        guard job.action == "inspect", job.hasSource, job.files.count == 1,
              job.files[0].count <= PDFFormatSafety.maximumBytes,
              job.params.objectValue?.count == 1, let number = job.params["page"]?.intValue,
              number > 0, job.extensionName == nil else { throw FormatFailure.invalid }
        let safety = PDFFormatSafety()
        let document = try safety.open(job.files[0])
        guard !document.isEncrypted, document.pageCount <= 256, number <= document.pageCount,
              let page = document.page(at: number - 1), let source = page.pageRef else { throw FormatFailure.invalid }
        try safety.check(page)
        let size = source.getBoxRect(.cropBox).size
        let rotated = !source.rotationAngle.isMultiple(of: 180)
        let oriented = rotated ? CGSize(width: size.height, height: size.width) : size
        return try draw(size: oriented, page: number, pages: document.pageCount, fullPage: true) { context, bounds in
            // Core Graphics' aspect-fit transform can leave a small page at
            // native size. Map the rotated crop box to points first, then
            // scale the context to the exact integer dimensions of the raster.
            context.scaleBy(x: bounds.width / oriented.width, y: bounds.height / oriented.height)
            context.concatenate(source.getDrawingTransform(.cropBox, rect: CGRect(origin: .zero, size: oriented),
                                                           rotate: 0, preserveAspectRatio: true))
            context.drawPDFPage(source)
        }
    }

    private static func draw(size: CGSize, page: Int, pages: Int, fullPage: Bool = false,
                             paint: (CGContext,CGRect) -> Void) throws -> FormatResult {
        let scale = min(fullPage ? 3 : 1, CGFloat(fullPage ? 1_600 : edge) / max(size.width, size.height))
        let width = max(1,Int(size.width * scale)), height = max(1,Int(size.height * scale))
        guard let context = CGContext(data:nil,width:width,height:height,bitsPerComponent:8,bytesPerRow:width*4,
                                      space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.noneSkipLast.rawValue)
        else { throw FormatFailure.failed }
        let bounds = CGRect(x:0,y:0,width:width,height:height)
        context.setFillColor(gray:1,alpha:1)
        context.fill(bounds)
        paint(context,bounds)
        context.flush()
        guard let memory = context.data else { throw FormatFailure.failed }
        var pixels = Data(bytes:memory,count:width*height*4)
        for offset in stride(from:3,to:pixels.count,by:4) { pixels[offset] = 255 }
        if fullPage {
            return FormatResult(.object(["width": .number(Double(width)), "height": .number(Double(height)),
                                         "page": .number(Double(page)), "pages": .number(Double(pages))]), bytes: pixels)
        }
        return FormatResult(.object(["type":.string("bitmap"),"width":.number(Double(width)),
            "height":.number(Double(height)),"page":.number(Double(page)),"pages":.number(Double(pages)),
            "rgbx":.string(pixels.base64EncodedString())]))
    }
}
