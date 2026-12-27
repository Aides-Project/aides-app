import Foundation
import ImageIO
import UniformTypeIdentifiers

enum ChatImageSnapshot {
    static let maximumSourceBytes = 32 * 1_024 * 1_024
    static let maximumImageBytes = 256 * 1_024
    static let maximumImageCount = 3
    static let maximumGroupBytes = 512 * 1_024
    private static let longestSide = 1_280
    private static let formats: [UTType] = [.jpeg, .png, .heic, .tiff, .gif, .webP]

    static func supports(_ url: URL) -> Bool {
        // Launch Services may be unavailable to an isolated client. Suffixes
        // only select the decoder, which still verifies the actual container.
        if ["jpg", "jpeg", "png", "heic", "tif", "tiff", "gif", "webp"].contains(url.pathExtension.lowercased()) {
            return true
        }
        guard let type = UTType(filenameExtension: url.pathExtension) else { return false }
        return formats.contains { type.conforms(to: $0) }
    }

    private static func validated(_ bytes: Data) throws -> (CGImageSource, Int, Int) {
        guard bytes.count <= maximumSourceBytes,
              let source = CGImageSourceCreateWithData(bytes as CFData, nil),
              let identifier = CGImageSourceGetType(source),
              formats.contains(where: { $0.identifier == identifier as String || UTType(identifier as String)?.conforms(to: $0) == true }),
              let (width, height) = dimensions(of: source),
              width <= 100_000_000 / height else {
            throw ChatAttachmentError.image
        }
        return (source, width, height)
    }

    /// Decode one oriented frame. Coordinates in review are always relative
    /// to the upright original, including when the decoder scales it down.
    static func original(_ bytes: Data) throws -> (image:CGImage, size:CGSize, orientation:Int, multiple:Bool) {
        let (source,width,height) = try validated(bytes)
        guard CGImageSourceGetStatus(source) == .statusComplete else { throw ChatAttachmentError.image }
        let metadata = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String:Any]
        let rotation = metadata?[kCGImagePropertyOrientation as String] as? Int ?? 1
        let size = (5...8).contains(rotation) ? CGSize(width:height,height:width) : CGSize(width:width,height:height)
        let scale = min(1, sqrt(11_950_000 / (size.width * size.height)))
        let options = [
            kCGImageSourceCreateThumbnailFromImageAlways:true,
            kCGImageSourceCreateThumbnailWithTransform:true,
            kCGImageSourceThumbnailMaxPixelSize:min(6144, Int(CGFloat(max(width,height)) * scale))
        ] as CFDictionary
        guard (1...8).contains(rotation),
              let image = CGImageSourceCreateThumbnailAtIndex(source,0,options),
              image.height > 0, image.width > 0, max(image.width,image.height) <= 6144,
              image.width <= 12_000_000 / image.height else { throw ChatAttachmentError.image }
        return (image, size, rotation, CGImageSourceGetCount(source) > 1)
    }

    static func make(from bytes: Data, budget: Int = maximumImageBytes) throws -> Data {
        let (source,_,_) = try validated(bytes)
        for edge in [longestSide, 960, 640, 384] {
            let options = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: edge
            ] as CFDictionary
            guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options) else {
                throw ChatAttachmentError.image
            }
            let bytes = NSMutableData()
            guard let destination = CGImageDestinationCreateWithData(bytes, UTType.jpeg.identifier as CFString, 1, nil) else {
                throw ChatAttachmentError.image
            }
            CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.8] as CFDictionary)
            if CGImageDestinationFinalize(destination), bytes.length <= min(maximumImageBytes, budget) {
                return bytes as Data
            }
        }
        throw budget < maximumImageBytes ? ChatAttachmentError.imageSize : ChatAttachmentError.image
    }

    static func isValid(_ bytes: Data) -> Bool {
        guard !bytes.isEmpty, bytes.count <= maximumImageBytes,
              let source = CGImageSourceCreateWithData(bytes as CFData, nil),
              CGImageSourceGetType(source) as String? == UTType.jpeg.identifier,
              CGImageSourceGetStatus(source) == .statusComplete,
              let (width, height) = dimensions(of: source) else { return false }
        return max(width, height) <= longestSide
    }

    private static func dimensions(of source: CGImageSource) -> (Int, Int)? {
        guard let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any],
              let width = properties[kCGImagePropertyPixelWidth as String] as? Int, width > 0,
              let height = properties[kCGImagePropertyPixelHeight as String] as? Int, height > 0 else {
            return nil
        }
        return (width, height)
    }
}
