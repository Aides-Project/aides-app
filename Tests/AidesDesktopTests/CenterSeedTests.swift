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
}
