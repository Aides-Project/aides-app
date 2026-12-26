import AidesCore
import Foundation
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
