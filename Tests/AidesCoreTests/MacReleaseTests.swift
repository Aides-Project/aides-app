import AidesCore
import Foundation
import Testing

struct MacReleaseTests {
    @Test func manualGitHubChecksOnlyOfferCompleteStableUpgrades() throws {
        let channel = MacRelease.Channel.github
        #expect(channel.latestURL.absoluteString == "https://api.github.com/repos/Aides-Project/aides-app/releases/latest")
        if AidesVersion.current == "0.7.4" { #expect(MacRelease.Channel.current == channel) }
        func check(_ tag: String, installed: String = "0.5.0", arch: String = "arm64",
                   draft: Bool = false, preview: Bool = false, state: String = "uploaded") throws -> MacRelease.Available? {
            let names = ["Aides-0.7.4-arm64.dmg", "appcast.xml", "SHA256SUMS.txt"]
            let assets: [[String: Any]] = names.map { ["name": $0, "size": 100, "state": state] }
            let data = try JSONSerialization.data(withJSONObject: [
                "tag_name": tag, "draft": draft, "prerelease": preview,
                "assets": assets, "html_url": "https://example.invalid/"
            ])
            return try channel.update(from: data, after: installed, build: 10, architecture: arch,
                                      system: .init(majorVersion: 15, minorVersion: 0, patchVersion: 0))
        }
        for tag in ["0.7.4", "v0.7.4"] {
            let result = try check(tag, installed: "0.7.3")
            #expect(try check(tag, installed: "0.5.0")?.version == "0.7.4")
            #expect(result?.version == "0.7.4")
            #expect(result?.releaseURL.absoluteString == "https://github.com/Aides-Project/aides-app/releases/tag/" + tag)
        }
        #expect(try check("0.7.4", installed: "0.7.4") == nil)
        #expect(try check("0.7.4", installed: "0.10.0") == nil)
        #expect(try check("0.7.4", arch: "x86_64") == nil)
        #expect(throws: (any Error).self) { try check("0.7.4", draft: true) }
        #expect(throws: (any Error).self) { try check("0.7.4", preview: true) }
        #expect(throws: (any Error).self) { try check("0.7.4", state: "new") }
        #expect(throws: (any Error).self) { try check("0.7.4/../") }
        #expect(throws: (any Error).self) { try check("0.6.2") }
    }

    @Test func websiteAndClientShareManualUpdateVectors() throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appending(path: "distribution/vectors.json")
        let cases = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String:Any])
        let sample = try #require(cases["example"] as? [String:Any])
        let data = try JSONSerialization.data(withJSONObject: sample, options: .withoutEscapingSlashes)
        let latest = try MacRelease.parse(data)
        #expect(MacRelease.Channel.production.latestURL.absoluteString == "https://download.aides.dev/macos/latest.json")
        func update(_ version: String, _ build: Int = 10, _ architecture: String = "arm64",
                    _ system: Int = 15) -> MacRelease.Available? {
            latest.update(after: version, build: build, architecture: architecture,
                          system: .init(majorVersion: system, minorVersion: 0, patchVersion: 0))
        }
        #expect(update("1.9.2")?.releaseURL.absoluteString == "https://aides.dev/download")
        for version in ["1.10.0","2.0.0","Development","1.00.1","v1.0.0"] { #expect(update(version) == nil) }
        #expect(update("1.0.0", 42) == nil)
        #expect(update("1.0.0", 10, "arm64", 14) == nil)
        #expect(update("1.0.0", 10, "x86_64") == nil)
        for change in try #require(cases["reject"] as? [[String:Any]]) {
            let invalid = try JSONSerialization.data(withJSONObject: sample.merging(change) { _, value in value }, options: .withoutEscapingSlashes)
            #expect(throws: (any Error).self) { try MacRelease.parse(invalid) }
        }
        #expect(throws: (any Error).self) { try MacRelease.parse(Data(repeating: 32, count: MacRelease.limit) + data) }
        let duplicate = Data("{\"build\":42,".utf8) + data.dropFirst()
        #expect(throws: (any Error).self) { try MacRelease.parse(duplicate) }
    }
}
