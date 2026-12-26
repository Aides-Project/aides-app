import AidesCore
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// The detail approval identifies an object and an attribution, never a URL.
/// Re-read rights on both sides of the download. No API or image bytes are cached.
struct MetImageFetch: Sendable {
    static let headers = ["accept": "image/jpeg", "user-agent": PublicCatalog.agent]
    static let limit = 4 << 20
    let objectID: String
    let revision: String
    let citationDigest: String

    struct Result: Sendable {
        let width: Int
        let height: Int
        let png: Data
        let citation: String
    }

    func load(using transport: ServiceTransport,
              check: @escaping @Sendable () async throws -> Void) async throws -> Result {
        guard objectID.wholeMatch(of: /[1-9][0-9]{0,9}/) != nil else { throw ComponentAdapterError.invalid }
        let api = try ServiceEndpoint(official: "https://collectionapi.metmuseum.org/public/collection")
        let detail = try api.url(segments: ["v1", "objects", objectID])
        func read() async throws -> CJ {
            try await check()
            let response = try await transport.send(api, url: detail, method: "GET", headers: PublicCatalog.headers,
                                                    limit: 2 << 20, timeout: 12, beforeWrite: check)
            try await check()
            guard response.status == 200, response.headers["content-range"] == nil,
                  response.headers["content-type"]?.split(separator: ";").first?.lowercased() == "application/json"
            else { throw ComponentAdapterError.unavailable }
            let raw = try ComponentJSONDocument.decode(response.body, path: "met", unsignedNumberKeys: ["objectID"])
            guard raw["error"] == nil, raw["errors"] == nil else { throw ComponentAdapterError.invalid }
            return raw
        }

        guard let preview = try await MetRights.preview(read(), objectID: objectID),
              preview.revision == revision,
              ComponentAdapterHost.digest(Data(preview.citation.utf8)) == citationDigest
        else { throw ComponentAdapterError.denied }
        let source = try ServiceEndpoint(official: "https://images.metmuseum.org/CRDImages")
        let url = try source.validate(preview.url.absoluteString)
        try await check()
        let response = try await transport.send(source, url: url, method: "GET", headers: Self.headers,
                                                limit: Self.limit, timeout: 12, beforeWrite: check)
        try await check()
        let result = try Self.render(response, citation: preview.citation)
        guard try await preview.revalidated(with: read()) else { throw ComponentAdapterError.denied }
        try await check()
        return result
    }

    /// Bound the compressed representation, dimensions and pixel product before
    /// decoding. Draw oriented pixels on a new surface so embedded metadata,
    /// thumbnails and unsafe source bytes cannot reach even the paired client.
    static func render(_ response: ServiceResponse, citation: String) throws -> Result {
        try Task.checkCancellation()
        let bytes = response.body
        guard bytes.count <= limit else { throw ComponentAdapterError.limit }
        guard response.status == 200, response.headers["content-range"] == nil,
              response.headers["content-type"]?.lowercased() == "image/jpeg",
              bytes.starts(with: [0xff, 0xd8, 0xff]), bytes.suffix(2).elementsEqual([0xff, 0xd9]),
              let source = CGImageSourceCreateWithData(bytes as CFData, nil),
              CGImageSourceGetType(source) as String? == UTType.jpeg.identifier,
              CGImageSourceGetCount(source) == 1, CGImageSourceGetStatus(source) == .statusComplete,
              let fields = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String:Any],
              let width = fields[kCGImagePropertyPixelWidth as String] as? Int,
              let height = fields[kCGImagePropertyPixelHeight as String] as? Int,
              (1...8192).contains(width), (1...8192).contains(height), width * height <= 16_000_000
        else { throw ComponentAdapterError.invalid }
        let options = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                       kCGImageSourceCreateThumbnailWithTransform: true,
                       kCGImageSourceThumbnailMaxPixelSize: 640] as CFDictionary
        guard let frame = CGImageSourceCreateThumbnailAtIndex(source, 0, options),
              (1...640).contains(frame.width), (1...640).contains(frame.height),
              CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete,
              let rgb = CGColorSpace(name: CGColorSpace.sRGB),
              let canvas = CGContext(data: nil, width: frame.width, height: frame.height,
                                     bitsPerComponent: 8, bytesPerRow: 0, space: rgb,
                                     bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { throw ComponentAdapterError.invalid }
        canvas.draw(frame, in: CGRect(x: 0, y: 0, width: frame.width, height: frame.height))
        let data = NSMutableData()
        guard let image = canvas.makeImage(),
              let target = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil)
        else { throw ComponentAdapterError.failed }
        CGImageDestinationAddImage(target, image, nil)
        guard CGImageDestinationFinalize(target), data.length <= 2 << 20,
              ArtifactFormat.png.accepts(data as Data) else { throw ComponentAdapterError.failed }
        return Result(width: image.width, height: image.height, png: data as Data, citation: citation)
    }
}
