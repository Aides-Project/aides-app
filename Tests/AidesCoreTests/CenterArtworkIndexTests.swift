import AidesCore
import Foundation
import Testing

struct CenterArtworkIndexTests {
    @Test func sharedArtworkVectors() throws {
        let url = URL(fileURLWithPath:#filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path:"Fixtures/ComponentArtwork/vectors.json")
        let fixture = try JSONDecoder().decode(ComponentJSON.self, from:Data(contentsOf:url))
        let text = try #require(fixture["valid"]?.stringValue)
        let manifest = try CenterArtworkIndex(data:Data(text.utf8))
        let paired = try CenterArtworkIndex(manifest.content)
        let rows = try #require(manifest.content["entries"]?.arrayValue)
        #expect(rows.count == 2)
        for row in rows {
            let png = try #require(row["png"]?.stringValue)
            let kind = try #require(row["kind"]?.stringValue)
            let scale = try #require(row["scale"]?.intValue)
            #expect(paired.file(png:png,kind:kind,scale:scale) == row)
            #expect(paired.file(png:png,kind:kind,scale:3-scale) == nil)
            #expect(paired.file(png:png,kind:"color",scale:scale) == nil)
        }
        for item in try #require(fixture["invalid"]?.arrayValue) {
            let input = try #require(item["json"]?.stringValue)
            #expect(throws:(any Error).self, "\(item["name"]?.stringValue ?? "")") {
                try CenterArtworkIndex(data:Data(input.utf8))
            }
        }
        let oversized = Data(text.utf8) + Data(repeating:0x20, count:CenterArtworkIndex.limit)
        #expect(throws:(any Error).self) { try CenterArtworkIndex(data:oversized) }
    }
}
