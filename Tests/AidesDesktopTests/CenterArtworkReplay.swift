#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

extension CenterEvidenceTests {
    /// Test a genuine local miss even when another test warmed the shared image
    /// pipeline. Pair a PNG-only host and a modern host with separate clients.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_CENTER_REGISTRY"] != nil &&
                       ProcessInfo.processInfo.environment["AIDES_CENTER_FEED"] != nil &&
                       ProcessInfo.processInfo.environment["AIDES_COMPONENT_EVIDENCE"] != nil))
    func artworkMissReopenAndDisconnect() async throws {
        let env = ProcessInfo.processInfo.environment
        let snapshot = URL(fileURLWithPath: try #require(env["AIDES_CENTER_REGISTRY"]))
        let feed = URL(fileURLWithPath: try #require(env["AIDES_CENTER_FEED"]), isDirectory: true)
        for mode in [CenterEvidenceHost.Mode.normal, .pngOnly] {
            let host = try CenterEvidenceHost(snapshot: snapshot, feed: feed, mode: mode)
            let client = host.client()
            await client.refresh()
            let catalog = try await client.request("index")
            let entry = try #require(catalog.items("entries").first { $0.fieldID == "weather" })
            let pipeline = ImagePipeline(store: ImageStore(directory: nil))
            let media = CenterMedia(pipeline: pipeline, useSeed: false)
            await media.load(client: client, catalog: catalog, locale: "en")
            #expect(media.layout == nil)
            let file = try #require(media.references(for: entry, kind: "banner", scale: 1).first)
            let mapped = host.artwork?.file(png: file.original, kind: "banner", scale: 1)
            #expect(file.format == (mapped == nil ? .png : .webp))
            #expect(pipeline.peek(file, from: media) == nil)
            async let first = pipeline.load(file, from: media)
            async let second = pipeline.load(file, from: media)
            let (left, right) = await (first, second)
            try #require(left?.width == 896 && right?.height == 256)
            try #require(host.imageRequests.count == 1)
            #expect(host.imageRequests.first?["sha256"] == .string(file.digest))
            #expect(host.imageRequests.first?["kind"] == .string(mapped == nil ? "asset" : "artworkAsset"))
            #expect(host.imageRequests.first?["component"] == .string("weather"))
            #expect(host.imageRequests.first?["asset"] == .string("banner"))

            media.reset()
            #expect(pipeline.peek(file, from: media) == nil)
            await media.load(client: client, catalog: catalog, locale: "en")
            let next = try #require(media.references(for: entry, kind: "banner", scale: 1).first)
            #expect(media.layout != nil && next.scope != file.scope)
            #expect(pipeline.peek(next, from: media) != nil)
            #expect(host.imageRequests.count == 1)
            if mode == .pngOnly {
                #expect(host.requests.allSatisfy { $0["kind"] != .string("artworkIndex") &&
                                                    $0["kind"] != .string("artworkAsset") })
            }
            client.invalidate()
            #expect(pipeline.peek(next, from: media) == nil && media.index == nil)
        }
    }
}
#endif
