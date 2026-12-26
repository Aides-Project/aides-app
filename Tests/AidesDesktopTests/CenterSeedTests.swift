import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

struct CenterSeedTests {
    @Test func onlyReadTheRequestedLocaleAndTreatArtworkAsOptional() throws {
        let manager = FileManager.default
        let directory = manager.temporaryDirectory.resolvingSymlinksInPath().appending(component: UUID().uuidString)
        try manager.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? manager.removeItem(at: directory) }
        func read(_ language: String = "en") -> CenterSeed? {
            CenterSeed.read(locale: language, directory: directory)
        }
        let file = directory.appending(component: "en.json")
        let index = #"{"schemaVersion":1,"locale":"en","entries":[],"features":[],"daily":[],"topics":[]}"#
        try Data(index.utf8).write(to: file)
        #expect(read()?.index["locale"] == .string("en"))
        #expect(read("../en") == nil)
        #expect(read("zh") == nil)
        try manager.copyItem(at: file, to: directory.appending(component: "zh.json"))
        #expect(read("zh") == nil)
        let artwork = directory.appending(component: "artwork.json")
        try Data("{}".utf8).write(to: artwork)
        let fallback = try #require(read())
        #expect(fallback.artwork == nil)
        try Data(repeating: 32, count: (2 << 20) + 1).write(to: file)
        #expect(read() == nil)
        try manager.removeItem(at: file)
        try manager.createSymbolicLink(at: file, withDestinationURL: directory.appending(component: "zh.json"))
        #expect(read() == nil)
    }

    @Test func copiedSeedResolvesBothLocalesAndPublicImages() async throws {
        for locale in ["en", "zh"] {
            let loaded = await CenterSeed.load(locale: locale)
            let seed = try #require(loaded)
            #expect(seed.index["locale"] == .string(locale))
            #expect(seed.artwork != nil)
            let entries = try #require(seed.index["entries"]?.arrayValue)
            guard let record = entries.first else { continue } // All recommendations may be withdrawn.
            #expect(record["detail"] == nil)
            let color = try #require(record["assets"]?["color"]?.arrayValue?.first)
            let digest = try #require(color["sha256"]?.stringValue)
            let size = try #require(color["bytes"]?.intValue)
            let reference = try #require(ImageReference(source: "fixture", scope: UUID(), resource: "seed",
                kind: "color", original: digest, digest: digest, format: .png, bytes: size,
                width: 72, height: 72, scale: 1, policy: .bundleOnly))
            let url = try #require(DesktopResources.bundledImage(for: reference))
            let data = try Data(contentsOf: url)
            #expect(reference.matches(data))
        }
    }
}
