import AidesCore
import Foundation
import ImageIO

/// The encoded file and any metadata stay out of view state. Decode just
/// the visible page, downsampling until the user asks for a closer look.
struct ChatGalleryImage: Sendable {
    let bitmap: CGImage
    let pixels: CGSize
    let format: ArtifactFormat
    let digest: String

    var isFullSize: Bool {
        bitmap.width == Int(pixels.width) && bitmap.height == Int(pixels.height)
    }

    var hasAlpha: Bool {
        switch bitmap.alphaInfo {
        case .none, .noneSkipFirst, .noneSkipLast: false
        default: true
        }
    }

    @MainActor static func load(_ context: ChatBlockContext, edge: Int) async throws -> Self {
        let download = try await context.artifact(for: .display)
        let decoded = try await decode(download.data, format: download.format, edge: edge)
        try Task.checkCancellation()
        guard context.isCurrent, decoded.digest == download.sha256 else { throw CancellationError() }
        return decoded
    }

    @concurrent static func decode(_ data: Data, format: ArtifactFormat, edge: Int) async throws -> Self {
        try Task.checkCancellation()
        let start = ContinuousClock.now
        guard (1...8192).contains(edge), format == .jpeg || format == .png,
              format.accepts(data),
              let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let metadata = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any],
              let width = metadata[kCGImagePropertyPixelWidth as String] as? Int,
              let height = metadata[kCGImagePropertyPixelHeight as String] as? Int else {
            throw ChatAttachmentError.image
        }

        let orientation = metadata[kCGImagePropertyOrientation as String] as? Int ?? 1
        let pixels = orientation >= 5 ? CGSize(width: height, height: width) : CGSize(width: width, height: height)
        let bound = min(edge, max(width, height))
        let options = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: bound
        ] as CFDictionary
        try Task.checkCancellation()
        guard (1...8).contains(orientation),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options),
              CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete,
              (1...bound).contains(image.width), (1...bound).contains(image.height),
              image.width * image.height <= MessagePresentationLimits.maxDecodedPixels,
              start.duration(to: .now) <= .milliseconds(MessagePresentationLimits.maxRenderMilliseconds)
        else { throw ChatAttachmentError.image }
        try Task.checkCancellation()
        return Self(bitmap: image, pixels: pixels, format: format, digest: ArtifactFormat.digest(data))
    }
}

/// Scale 1 means one source pixel per display pixel, even on Retina.
struct ChatGalleryScale {
    let pixels: CGSize
    let viewport: CGSize
    let displayScale: CGFloat

    var fit: CGFloat {
        min(1, max(1, viewport.width) * displayScale / pixels.width,
            max(1, viewport.height) * displayScale / pixels.height)
    }

    func size(at zoom: CGFloat?) -> CGSize {
        let factor = (zoom ?? fit) / displayScale
        return CGSize(width: pixels.width * factor, height: pixels.height * factor)
    }

    func step(_ zoom: CGFloat?, by factor: CGFloat) -> CGFloat? {
        let value = min(8, (zoom ?? fit) * factor)
        return value <= fit ? nil : value
    }
}
