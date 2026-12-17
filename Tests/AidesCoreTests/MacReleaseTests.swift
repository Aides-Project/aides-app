import AidesCore
import Foundation
import Testing

struct MacReleaseTests {
    @Test func websiteAndClientShareManualUpdateVectors() throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appending(path: "distribution/vectors.json")
        let cases = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String:Any])
        let sample = try #require(cases["example"] as? [String:Any])
        let data = try JSONSerialization.data(withJSONObject: sample, options: .withoutEscapingSlashes)
        let latest = try MacRelease.parse(data)
        #expect(MacRelease.latestURL.absoluteString == "https://download.aides.dev/macos/latest.json")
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
