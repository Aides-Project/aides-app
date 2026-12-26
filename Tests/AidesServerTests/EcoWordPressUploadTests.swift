import AidesCore
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import AidesServer

struct EcoWordPressUploadTests {
    private let path = ["wp-json", "wp", "v2", "media"]

    private func image(_ type: UTType = .png, width: Int = 2) throws -> Data {
        let context = try #require(CGContext(data: nil, width: width, height: 1, bitsPerComponent: 8,
                                             bytesPerRow: 0, space: CGColorSpaceCreateDeviceGray(),
                                             bitmapInfo: CGImageAlphaInfo.none.rawValue))
        let bytes = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(bytes, type.identifier as CFString, 1, nil))
        let pixel = try #require(context.makeImage())
        CGImageDestinationAddImage(destination, pixel, nil)
        try #require(CGImageDestinationFinalize(destination))
        return bytes as Data
    }

    @Test func exactFormAndBoundPath() throws {
        let site = try ServiceEndpoint(bound: "https://site.test/blog", privateNetwork: false)
        #expect(try site.url(segments: path).absoluteString == "https://site.test/blog/wp-json/wp/v2/media")
        for (name, mime, bytes, alt) in [
            ("会议 1.PNG", "image/png", try image(), "窗口与「地图」 & \"test\""),
            ("header.jpeg", "image/jpeg", try image(.jpeg), "")
        ] {
            let command = ServiceCommand.wordpressUpload(name: name, mime: mime, data: bytes, alt: alt)
            let plan = try command.prepare(on: site, path: path, action: "create", headers: [:], profile: "wordpress")
            #expect(plan.mutating && plan.method == "POST")
            let header = try #require(plan.headers["content-type"])
            let prefix = "multipart/form-data; boundary="
            #expect(header.hasPrefix(prefix) && plan.headers.count == 1)
            let boundary = header.dropFirst(prefix.count)
            #expect(!boundary.isEmpty && boundary.count <= 70)
            var expected = Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"\(name)\"\r\nContent-Type: \(mime)\r\n\r\n".utf8)
            expected.append(bytes)
            expected.append(Data("\r\n--\(boundary)\r\nContent-Disposition: form-data; name=\"alt_text\"\r\n\r\n\(alt)\r\n--\(boundary)--\r\n".utf8))
            #expect(plan.body == expected)
        }
    }

    @Test func refusesOtherRoutesMethodsAndHeaders() throws {
        let site = try ServiceEndpoint(bound: "https://site.test", privateNetwork: false)
        let command = ServiceCommand.wordpressUpload(name: "photo.png", mime: "image/png", data: try image(), alt: "")
        for (profile, action, segments) in [
            ("paperless", "create", path), ("wordpress", "read", path), ("wordpress", "update", path),
            ("wordpress", "delete", path), ("wordpress", "create", path + ["1"]),
            ("wordpress", "create", ["wp-json", "wp", "v2", "posts"])
        ] {
            #expect(throws: ComponentAdapterError.denied) {
                try command.prepare(on: site, path: segments, action: action, headers: [:], profile: profile)
            }
        }
        for name in ["Authorization", "Content-Type", "X-HTTP-Method-Override", "If-Match", "Accept"] {
            #expect(throws: ComponentAdapterError.denied) {
                try command.prepare(on: site, path: path, action: "create", headers: [name: "\"injected\""], profile: "wordpress")
            }
        }
    }

    @Test func rejectsInjectionAndSpoofedOrUnboundedImages() throws {
        let bytes = try image()
        for name in ["../a.png", "a\\b.png", "a\r\nX: 1.png", "\"x.png", ".png", "a.php.png",
                     "a.png ", " a.png", "a .png", "a.svg", "a.jpg", String(repeating: "图", count: 42) + ".png"] {
            #expect(throws: ComponentAdapterError.denied) {
                try WordPressMediaUpload.validate(name: name, mime: "image/png", data: bytes, alt: "")
            }
        }
        for alt in ["a\r\n--boundary", "x\u{0}", "x\u{2028}", String(repeating: "a", count: 2049)] {
            #expect(throws: ComponentAdapterError.denied) {
                try WordPressMediaUpload.validate(name: "a.png", mime: "image/png", data: bytes, alt: alt)
            }
        }
        for mime in ["image/jpeg", "text/html", "image/png\r\nX: 1"] {
            #expect(throws: ComponentAdapterError.denied) {
                try WordPressMediaUpload.validate(name: "a.png", mime: mime, data: bytes, alt: "fixture")
            }
        }
        let oversized = bytes.prefix(8) + Data(repeating: 0, count: 8 << 20) + bytes.suffix(12)
        for bad in [Data(), try image(.jpeg), Data(bytes.dropLast()), bytes + Data([0]),
                    bytes.prefix(8) + bytes.suffix(12), try image(width: 8193), oversized] {
            #expect(throws: ComponentAdapterError.denied) {
                try WordPressMediaUpload.validate(name: "a.png", mime: "image/png", data: bad, alt: "")
            }
        }
    }
}
