import AidesCore
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

@MainActor
struct CloudProviderLogoTests {
    @Test func packagedMarksLoadAtOriginalSizeWithoutWritingCache() async throws {
        let source = CloudProviderLogos.shared
        let cache = FileManager.default.temporaryDirectory.appending(component: UUID().uuidString)
        let pipeline = ImagePipeline(store: ImageStore(directory: cache))

        for provider in CloudProvider.allCases {
            let reference = try #require(source.reference(for: provider))
            #expect(reference.policy == .bundleOnly)
            #expect(reference.resource == provider.rawValue)
            #expect(reference.format == .png)
            #expect(pipeline.peek(reference, from: source) == nil)
            let loaded = await pipeline.load(reference, from: source)
            let image = try #require(loaded)
            #expect(image.width == reference.width)
            #expect(image.height == reference.height)
            #expect(pipeline.peek(reference, from: source) === image)
        }
        #expect(!FileManager.default.fileExists(atPath: cache.path))
    }

    @Test func warmFirstFrameKeepsSizeAndProviderColor() async throws {
        let source = CloudProviderLogos.shared
        for provider in CloudProvider.allCases {
            let reference = try #require(source.reference(for: provider))
            _ = try #require(await ImagePipeline.shared.load(reference, from: source))
            for scheme in [ColorScheme.light, .dark] {
                for size in [25, 29] {
                    let view = CloudSeriesLogo(provider: provider, size: CGFloat(size))
                        .environment(\.colorScheme, scheme)
                    let image = try #require(ImageRenderer(content: view).cgImage)
                    #expect(image.width == size && image.height == size)
                    let bitmap = NSBitmapImageRep(cgImage: image)
                    let ink = (0..<size * size).compactMap { index -> NSColor? in
                        let color = bitmap.colorAt(x: index % size, y: index / size)?.usingColorSpace(.sRGB)
                        return (color?.alphaComponent ?? 0) > 0.7 ? color : nil
                    }
                    try #require(!ink.isEmpty)
                    if provider == .openAI || provider == .xAI {
                        #expect(ink.allSatisfy { ($0.brightnessComponent > 0.5) == (scheme == .dark) })
                    } else {
                        #expect(ink.contains { $0.saturationComponent > 0.2 })
                    }
                }
            }
        }
    }

    @Test func rejectRelabelledMarksEvenWhenPixelsAreCached() async throws {
        let source = CloudProviderLogos.shared
        let pipeline = ImagePipeline(store: ImageStore(directory: nil))
        let logo = try #require(source.reference(for: .google))
        let image = await pipeline.load(logo, from: source)
        try #require(image != nil)

        for (resource, scope, policy) in [
            (CloudProvider.qwen.rawValue, logo.scope, logo.policy),
            (logo.resource, UUID(), logo.policy),
            (logo.resource, logo.scope, .publicCache)
        ] {
            let other = try #require(ImageReference(
                source: logo.source, scope: scope, resource: resource, kind: logo.kind,
                original: logo.original, digest: logo.digest, format: logo.format,
                bytes: logo.bytes, width: logo.width, height: logo.height, scale: logo.scale, policy: policy
            ))
            #expect(!source.permits(other))
            #expect(source.bundledImage(for: other) == nil)
            #expect(pipeline.peek(other, from: source) == nil)
            #expect(await pipeline.load(other, from: source) == nil)
        }
    }
}
