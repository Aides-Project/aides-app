#if DEBUG
import AidesCore
import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import AidesServer

struct GroupMetImageFetchTests {
    static func jpeg() throws -> Data {
        let rgb = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let context = try #require(CGContext(data: nil, width: 1280, height: 640, bitsPerComponent: 8,
            bytesPerRow: 0, space: rgb, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(red: 0.2, green: 0.6, blue: 0.1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 1280, height: 640))
        let data = NSMutableData()
        let target = try #require(CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil))
        let metadata = [kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFArtist: "PRIVATE-MET-EXIF"]]
        CGImageDestinationAddImage(target, try #require(context.makeImage()), metadata as CFDictionary)
        try #require(CGImageDestinationFinalize(target))
        return data as Data
    }

    @Test func decodeSingleJPEGAndEraseOriginal() throws {
        let source = try Self.jpeg()
        func preview(_ bytes: Data, mime: String = "image/jpeg", status: Int = 200) throws -> MetImageFetch.Result {
            try MetImageFetch.render(.init(status: status, headers: ["content-type": mime], body: bytes),
                                     citation: "Attribution")
        }
        let result = try preview(source)
        #expect(result.width == 640 && result.height == 320)
        #expect(ArtifactFormat.png.accepts(result.png))
        let marker = Data("PRIVATE-MET-EXIF".utf8)
        #expect(source.range(of: marker) != nil)
        #expect(result.png.range(of: marker) == nil)
        #expect(throws: ComponentAdapterError.invalid) { try preview(result.png) }
        #expect(throws: ComponentAdapterError.invalid) { try preview(source.dropLast(1)) }
        #expect(throws: ComponentAdapterError.invalid) { try preview(source, mime: "image/png") }
        #expect(throws: ComponentAdapterError.invalid) { try preview(source, status: 206) }
        #expect(throws: ComponentAdapterError.limit) { try preview(Data(count: MetImageFetch.limit + 1)) }

        // Alter only the declared SOF dimensions, without allocating a bomb.
        let sof = try #require(source.range(of: Data([0xff, 0xc0]))).lowerBound
        var huge = source
        huge.replaceSubrange((sof + 5)..<(sof + 9), with: [0x10, 0, 0x10, 0])
        #expect(throws: ComponentAdapterError.invalid) { try preview(huge) }
        huge.replaceSubrange((sof + 5)..<(sof + 9), with: [0, 0x04, 0x21, 0])
        #expect(throws: ComponentAdapterError.invalid) { try preview(huge) }
    }

    @Test func onlyFixedOriginAndHeadersAreAllowed() throws {
        let endpoint = try ServiceEndpoint(official: "https://images.metmuseum.org")
        let url = try #require(URL(string: "https://images.metmuseum.org/CRDImages/dp/web-large/DP814405.jpg"))
        let request = try ServiceTransport.fields(endpoint, url: url, method: "GET",
                                                   headers: MetImageFetch.headers, size: nil)
        #expect(request.first(name: "user-agent") == PublicCatalog.agent)
        #expect(request.first(name: "accept") == "image/jpeg")
        #expect(ServiceReadBudget.Pool(host: endpoint.host, path: url.path) == .met)
        for path in ["image.jpg", "CRDImages/dp/web-large/a.png", "CRDImages/dp/web-large/a.jpg?q=1"] {
            let other = try #require(URL(string: "https://images.metmuseum.org/" + path))
            #expect(throws: ServiceTransportError.request) {
                try ServiceTransport.fields(endpoint, url: other, method: "GET", headers: MetImageFetch.headers, size: nil)
            }
        }
        #expect(MetRights.approvedURL("https://images.metmuseum.org/CRDImages/dp/other/a.jpg", variant: "other") == nil)
        #expect(throws: ServiceTransportError.request) {
            try ServiceTransport.fields(endpoint, url: url, method: "POST", headers: MetImageFetch.headers, size: nil)
        }
        var headers = MetImageFetch.headers
        headers["authorization"] = "Bearer fixture"
        #expect(throws: ServiceTransportError.request) {
            try ServiceTransport.fields(endpoint, url: url, method: "GET", headers: headers, size: nil)
        }
    }
}
#endif
