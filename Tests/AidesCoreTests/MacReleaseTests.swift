import AidesCore
import Foundation
import Testing

struct MacReleaseTests {
    @Test func manualGitHubChecksOnlyOfferCompleteStableUpgrades() throws {
        let channel = MacRelease.Channel.github
        #expect(channel.latestURL.absoluteString == "https://api.github.com/repos/Aides-Project/aides-app/releases/latest")
        #expect(AidesVersion.current == "0.9.1")
        #expect(MacRelease.Channel.current == channel)
        func check(_ tag: String, installed: String = "0.5.0", dmgVersion: String = "0.8.0", arch: String = "arm64",
                   draft: Bool = false, preview: Bool = false, state: String = "uploaded") throws -> MacRelease.Available? {
            let names = ["Aides-\(dmgVersion)-arm64.dmg", "appcast.xml", "SHA256SUMS.txt"]
            let assets: [[String: Any]] = names.map { ["name": $0, "size": 100, "state": state] }
            let data = try JSONSerialization.data(withJSONObject: [
                "tag_name": tag, "draft": draft, "prerelease": preview,
                "assets": assets, "html_url": "https://example.invalid/"
            ])
            return try channel.update(from: data, after: installed, build: 10, architecture: arch,
                                      system: .init(majorVersion: 15, minorVersion: 0, patchVersion: 0))
        }
        for tag in ["0.9.1", "v0.9.1"] {
            let update = try check(tag, installed: "0.9.0", dmgVersion: AidesVersion.current)
            #expect(update?.version == AidesVersion.current)
            #expect(try check(tag, installed: AidesVersion.current, dmgVersion: AidesVersion.current) == nil)
            #expect(throws: (any Error).self) { try check(tag, installed: "0.9.0", dmgVersion: "0.9.0") }
        }
        for tag in ["0.8.0", "v0.8.0"] {
            let result = try check(tag, installed: "0.7.4")
            #expect(try check(tag, installed: "0.5.0")?.version == "0.8.0")
            #expect(result?.version == "0.8.0")
            #expect(result?.releaseURL.absoluteString == "https://github.com/Aides-Project/aides-app/releases/tag/" + tag)
        }
        #expect(try check("0.8.0", installed: "0.8.0") == nil)
        #expect(try check("0.8.0", installed: "0.10.0") == nil)
        #expect(try check("0.8.0", arch: "x86_64") == nil)
        #expect(throws: (any Error).self) { try check("0.8.0", draft: true) }
        #expect(throws: (any Error).self) { try check("0.8.0", preview: true) }
        #expect(throws: (any Error).self) { try check("0.8.0", state: "new") }
        #expect(throws: (any Error).self) { try check("0.8.0/../") }
        #expect(throws: (any Error).self) { try check("0.6.2") }
    }

    @Test func manualUpdateCanCrossTheBridgeWithoutChangingLegacyDiscovery() throws {
        let legacy = MacRelease.Channel.github
        let stable = MacRelease.Channel.production
        for tag in ["0.8.1", "v0.8.1"] {
            let assets = ["Aides-0.8.1-arm64.dmg", "appcast.xml", "SHA256SUMS.txt"].map {
                ["name": $0, "state": "uploaded", "size": 100] as [String: Any]
            }
            let bridge = try JSONSerialization.data(withJSONObject: [
                "tag_name": tag, "assets": assets, "draft": false, "prerelease": false
            ])
            let update = try legacy.update(from: bridge, after: "0.8.0", build: 17, architecture: "arm64")
            #expect(update?.releaseURL.absoluteString == "https://github.com/Aides-Project/aides-app/releases/tag/" + tag)
            #expect(throws: (any Error).self) {
                try stable.update(from: bridge, after: "0.8.1", build: 18, architecture: "arm64")
            }
        }
        let base = "https://download.aides.dev/macos/0.8.2/"
        let newer = try JSONSerialization.data(withJSONObject: [
            "schemaVersion": 1, "version": "0.8.2", "build": 19, "minimumSystemVersion": "15.0",
            "publishedAt": "2026-01-01T00:00:00Z", "architecture": "arm64", "sizeBytes": 100,
            "filename": "Aides-0.8.2-arm64.dmg", "sha256": String(repeating: "a", count: 64),
            "downloadURL": base + "Aides-0.8.2-arm64.dmg", "checksumsURL": base + "SHA256SUMS.txt",
            "releaseNotesURL": "https://aides.dev/changelog/0.8.2"
        ], options: .withoutEscapingSlashes)
        let update = try stable.update(from: newer, after: "0.8.1", build: 18, architecture: "arm64")
        #expect(update?.version == "0.8.2")
        #expect(update?.releaseURL.absoluteString == "https://aides.dev/download")
        #expect(try stable.update(from: newer, after: "0.8.1", build: 19, architecture: "arm64") == nil)
        #expect(try stable.update(from: newer, after: "0.8.3", build: 20, architecture: "arm64") == nil)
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
