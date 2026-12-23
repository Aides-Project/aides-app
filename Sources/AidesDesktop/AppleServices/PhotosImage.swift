import AidesCore
import Foundation
import ImageIO
import UniformTypeIdentifiers
import Vision

/// One still, decoded with the current orientation, rendered onto opaque sRGB.
/// Nothing from the input container, including the colour profile, EXIF, GPS,
/// depth, Live Photo movie, or thumbnail, is copied into the returned JPEG.
struct PhotosImage: Sendable {
    let jpeg: Data
    let width: Int
    let height: Int
    static let maxBytes = 24 << 20

    static func checkSize(width: Int, height: Int) throws {
        guard (1...16384).contains(width), (1...16384).contains(height),
              width * height <= 50_000_000 else { throw AppleFailure.tooLarge }
    }

    init(_ data: Data, preview: Bool = false) throws {
        try Task.checkCancellation()
        guard (1...Self.maxBytes).contains(data.count) else { throw AppleFailure.tooLarge }
        let formats: [UTType] = [.jpeg, .png, .heic, .tiff]
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let type = CGImageSourceGetType(source) as String?, formats.contains(where: { $0.identifier == type }),
              CGImageSourceGetCount(source) == 1, CGImageSourceGetStatus(source) == .statusComplete,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let w = properties[kCGImagePropertyPixelWidth] as? Int,
              let h = properties[kCGImagePropertyPixelHeight] as? Int else { throw AppleFailure.invalid }
        try Self.checkSize(width: w, height: h)
        let edge = min(max(w, h), preview ? 384 : 3072)
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                       kCGImageSourceCreateThumbnailWithTransform: true,
                                       kCGImageSourceThumbnailMaxPixelSize: edge]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
              image.width <= edge, image.height <= edge, CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete,
              let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8,
                                      bytesPerRow: 0, space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { throw AppleFailure.invalid }
        width = image.width
        height = image.height
        try Task.checkCancellation()
        let rect = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(rect)
        context.draw(image, in: rect)
        let buffer = NSMutableData()
        guard let pixels = context.makeImage(),
              let writer = CGImageDestinationCreateWithData(buffer, UTType.jpeg.identifier as CFString, 1, nil)
        else { throw AppleFailure.unavailable }
        CGImageDestinationAddImage(writer, pixels, [kCGImageDestinationLossyCompressionQuality: preview ? 0.7 : 0.9] as CFDictionary)
        guard CGImageDestinationFinalize(writer), buffer.length > 0 else { throw AppleFailure.invalid }
        guard buffer.length <= (preview ? 192 << 10 : 12 << 20) else { throw AppleFailure.tooLarge }
        jpeg = buffer as Data
    }

    /// The only model available here is the OS's on-device classifier. This
    /// path has no generic model hook, URL, text prompt or network fallback.
    func project(_ mode: PhotosMode) throws -> [String: ComponentJSON] {
        try Task.checkCancellation()
        switch mode {
        case .preview:
            return ["preview": .string(try PhotosImage(jpeg, preview: true).jpeg.base64EncodedString())]
        case .classify:
            let request = VNClassifyImageRequest()
            do { try VNImageRequestHandler(data: jpeg).perform([request]) }
            catch { throw AppleFailure.unavailable }
            try Task.checkCancellation()
            let labels = (request.results ?? []).filter { $0.confidence >= 0.2 && $0.confidence <= 1 }
                .sorted { $0.confidence > $1.confidence }.prefix(5)
            return ["labels": .array(labels.map {
                .object(["label": .string(String($0.identifier.prefix(96))), "confidence": .number(Double($0.confidence))])
            })]
        }
    }
}
