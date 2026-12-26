import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

@MainActor struct ArtworkViewTests {
    private final class Thumbnail: ImageSource {
        let scope = UUID()
        var allowed = true
        var fetches = 0

        func candidate(scale: Int) throws -> ImageReference {
            let digest = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
            return try #require(ImageReference(source: "fixture", scope: scope, resource: "cover", kind: "thumbnail",
                original: digest, digest: digest, format: .png, bytes: 3, width: 4, height: 4, scale: scale))
        }

        func allows(_ reference: ImageReference) -> Bool {
            allowed && reference == (try? candidate(scale: reference.scale))
        }

        func fetch(_ reference: ImageReference) async -> Data? {
            fetches += 1
            return Data("abc".utf8)
        }

        nonisolated func decode(_ data: Data, for reference: ImageReference) -> CGImage? {
            guard let buffer = CGContext(data: nil, width: 4, height: 4, bitsPerComponent: 8, bytesPerRow: 16,
                        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            else { return nil }
            buffer.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
            buffer.fill(CGRect(x: 0, y: 0, width: 4, height: 4))
            return buffer.makeImage()
        }
    }

    @Test func firstFrameUsesAuthorizedPixelsOrPreviewWithoutWaitingForTask() async throws {
        let source = Thumbnail()
        defer { ImagePipeline.shared.invalidate(scope: source.scope) }
        let small = try source.candidate(scale: 1)
        let large = try source.candidate(scale: 2)
        func firstPixel(_ references: [ImageReference]) throws -> NSColor {
            let view = ArtworkView(references: references, source: source, size: CGSize(width: 38, height: 38)) {
                Color.blue
            }
            let image = try #require(ImageRenderer(content: view).cgImage)
            #expect(image.width == 38 && image.height == 38)
            return try #require(NSBitmapImageRep(cgImage: image).colorAt(x: 19, y: 19)?.usingColorSpace(.sRGB))
        }
        _ = try #require(await ImagePipeline.shared.load(small, from: source))
        #expect(try firstPixel([small]).redComponent > 0.95)
        #expect(try firstPixel([large, small]).redComponent > 0.95)
        #expect(try firstPixel([large]).alphaComponent == 0)
        source.allowed = false
        #expect(try firstPixel([small]).blueComponent > 0.9)
        #expect(source.fetches == 1)
    }
}
