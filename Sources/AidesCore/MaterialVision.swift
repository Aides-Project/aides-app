import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers
import Vision

/// Bitmap coordinates use a top-left origin once the source is oriented.
/// Vision always gets an independent bitmap, even for a right-edge tile.
package enum MaterialVision {
    struct Line: Equatable {
        let value: String
        let box: CGRect
    }

    static func bitmap(_ width: Int, _ height: Int, draw: (CGContext) -> Void) throws -> CGImage {
        guard width > 0, height > 0, max(width,height) <= 6_144, width <= 12_000_000 / height,
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                  bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { throw ChatAttachmentError.image }
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.interpolationQuality = .high
        draw(context)
        guard let result = context.makeImage() else { throw ChatAttachmentError.image }
        return result
    }

    static func tile(_ source: CGImage, rect: CGRect, scale: Double = 1) throws -> CGImage {
        let full = CGRect(x: 0, y: 0, width: source.width, height: source.height)
        guard full.contains(rect), rect.width >= 1, rect.height >= 1, scale > 0, scale <= 3 else {
            throw ChatAttachmentError.image
        }
        return try bitmap(Int(rect.width * scale), Int(rect.height * scale)) { canvas in
            canvas.scaleBy(x: scale, y: scale)
            canvas.translateBy(x: -rect.minX, y: rect.maxY - full.height)
            canvas.draw(source, in: full)
        }
    }

    static func jpeg(_ image: CGImage, budget: Int = ChatImageSnapshot.maximumImageBytes) throws -> Data {
        for edge in [1280, 960, 640, 384] {
            let scale = min(1, Double(edge) / Double(max(image.width, image.height)))
            let frame = CGRect(x: 0, y: 0, width: image.width, height: image.height)
            let photo = try tile(image, rect: frame, scale: scale)
            let data = NSMutableData()
            guard let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil)
            else { throw ChatAttachmentError.image }
            CGImageDestinationAddImage(destination, photo, [kCGImageDestinationLossyCompressionQuality: 0.86] as CFDictionary)
            if CGImageDestinationFinalize(destination), data.length <= min(budget, ChatImageSnapshot.maximumImageBytes) {
                return data as Data
            }
        }
        throw ChatAttachmentError.imageSize
    }

    // Keep local recognizers from competing for unbounded decoder space.
    private static let slot = DispatchSemaphore(value: 2)

    static func recognize(_ image: CGImage, in rect: CGRect? = nil) throws -> [Line] {
        try Task.checkCancellation()
        guard slot.wait(timeout: .now() + .milliseconds(300)) == .success else {
            throw StorageError("Recognition is busy. Try again.")
        }
        defer { slot.signal() }
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.recognitionLanguages = ["zh-Hans", "en-US"]
        request.usesLanguageCorrection = false
        request.minimumTextHeight = 0.004
        try VNImageRequestHandler(cgImage: image, options: [:]).perform([request])
        try Task.checkCancellation()
        let frame = rect ?? CGRect(x: 0, y: 0, width: image.width, height: image.height)
        return (request.results ?? []).prefix(1500).compactMap { hit in
            guard let top = hit.topCandidates(1).first, !top.string.isEmpty else { return nil }
            let box = hit.boundingBox
            return Line(value: top.string, box: CGRect(x: frame.minX + frame.width * box.minX,
                y: frame.minY + frame.height * (1 - box.maxY), width: box.width * frame.width, height: box.height * frame.height))
        }
    }

    /// Divide the oriented source into bounded regions, with margins for
    /// characters on a boundary. Only one region owns each detected centre.
    /// Never hand a shared-stride subimage to Vision.
    static func inspect(_ source: CGImage, region: CGRect, deadline: ContinuousClock.Instant) throws -> [Line] {
        let columns = Int(ceil(region.width / 1320))
        let rows = Int(ceil(region.height / 2200))
        guard columns > 0, rows > 0, columns * rows <= 10 else { throw SelectedMaterial.narrow }
        var result = [Line]()
        for row in 0..<rows {
            for col in 0..<columns {
                try Task.checkCancellation()
                guard ContinuousClock.now < deadline else { throw SelectedMaterial.narrow }
                let width = region.width / Double(columns), height = region.height / Double(rows)
                let box = CGRect(x:region.minX + width*Double(col),y:region.minY + height*Double(row),
                                 width:width,height:height)
                let expanded = box.insetBy(dx:-60,dy:-36).integral.intersection(region)
                let found = try autoreleasepool {
                    let image = try tile(source,rect:expanded)
                    // Tiny regions can be classified upside down at native
                    // resolution. Enlarge only the already isolated pixels.
                    if max(image.width,image.height) <= 800 {
                        let full = CGRect(x:0,y:0,width:image.width,height:image.height)
                        let zoom = try tile(image,rect:full,scale:2)
                        return try recognize(zoom,in:expanded)
                    }
                    return try recognize(image,in:expanded)
                }
                result += found.filter { box.contains(CGPoint(x:$0.box.midX,y:$0.box.midY)) }
            }
        }
        guard result.count <= 5000 else { throw SelectedMaterial.narrow }
        return result
    }

    struct Row {
        let text: String
        let position: String
    }

    static func rows(_ lines: [Line]) -> [String] { grouped(lines).map(\.text) }

    static func grouped(_ lines: [Line]) -> [Row] {
        var rows = [[Line]]()
        for line in lines.sorted(by: { $0.box.midY < $1.box.midY }) {
            if let prior = rows.last?.first,
               abs(prior.box.midY - line.box.midY) < min(prior.box.height, line.box.height) * 0.55 {
                rows[rows.count-1].append(line)
            } else { rows.append([line]) }
        }
        return rows.map { row in
            let cells = row.sorted { $0.box.minX < $1.box.minX }
            // Coordinates are local review metadata. Never strip tokens
            // from OCR content: a real field can itself be "x793".
            let position = cells.map { "\(Int($0.box.minX)),\(Int($0.box.midY))" }.joined(separator:" | ")
            return Row(text:cells.map(\.value).joined(separator:" | "),position:position)
        }
    }
}
