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
            let mark = try #require(await ImagePipeline.shared.load(reference, from: source))
            for size in [25, 29] {
                let side = CGFloat(size) * 0.76
                let template = provider == .openAI || provider == .xAI
                let original = Image(decorative: mark, scale: CGFloat(reference.scale))
                    .renderingMode(template ? .template : .original).resizable().scaledToFit()
                    .frame(width: side, height: side).frame(width: CGFloat(size), height: CGFloat(size))
                for theme in DesktopTheme.allCases {
                    for scheme in [ColorScheme.light, .dark] {
                        let palette = theme.palette(dark: scheme == .dark)
                        let view = CloudSeriesLogo(provider: provider, size: CGFloat(size))
                            .environment(\.desktopAccent, DesktopAccent(theme: theme))
                            .environment(\.colorScheme, scheme)
                        let image = try #require(ImageRenderer(content: view).cgImage)
                        #expect(image.width == size && image.height == size)
                        // The themed tile is opaque. Render the trusted PNG directly over the
                        // expected shade in the same color space, including antialiased edges.
                        let expected = original.foregroundStyle(palette.text.color)
                            .background(palette.shade.color, in: .rect(cornerRadius: CGFloat(size) * 0.23))
                            .environment(\.colorScheme, scheme)
                        let referenceImage = try #require(ImageRenderer(content: expected).cgImage)
                        let delta = maximumDifference(image, referenceImage)
                        #expect(delta <= 2.0 / 255, "\(provider) \(size) \(theme) \(scheme)")
                    }
                }
            }
        }
    }

    private func maximumDifference(_ actual: CGImage, _ expected: CGImage) -> CGFloat {
        let bitmap = NSBitmapImageRep(cgImage: actual)
        let control = NSBitmapImageRep(cgImage: expected)
        guard actual.width == expected.width, actual.height == expected.height else { return 1 }
        var delta = CGFloat.zero
        for y in 0..<actual.height {
            for x in 0..<actual.width {
                guard let a = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB),
                      let b = control.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { return 1 }
                delta = max(delta, abs(a.redComponent - b.redComponent),
                            abs(a.greenComponent - b.greenComponent), abs(a.blueComponent - b.blueComponent),
                            abs(a.alphaComponent - b.alphaComponent))
            }
        }
        return delta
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
