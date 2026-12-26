import AidesCore
import CryptoKit
import Foundation
import Testing

/// A reader with no artwork capability must still be able to verify every
/// original image, including the icon that has no alternative representation.
struct CenterPNGVectorTests {
    private struct Vectors: Decodable {
        let center, files: [String: String]
    }

    private struct Index: Decodable {
        let locale: String
        let entries: [Row]

        struct Row: Decodable {
            let assets: [String: [Image]]
        }

        struct Image: Decodable {
            let path, sha256: String
            let scale, bytes, width, height: Int
        }
    }

    @Test func legacyPNGFallbacks() throws {
        let path = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Fixtures/ComponentArtwork/vectors.json")
        let decoder = JSONDecoder()
        let vectors = try decoder.decode(Vectors.self, from: Data(contentsOf: path))
        for language in ["en", "zh"] {
            let text = try #require(vectors.center[language])
            let index = try decoder.decode(Index.self, from: Data(text.utf8))
            #expect(index.locale == language)
            let row = try #require(index.entries.first)
            for kind in ["banner", "illustration", "color"] {
                let ref = try #require(row.assets[kind]?.first)
                let spec = try #require(CenterArtwork.artwork[kind])
                #expect((1...2).contains(ref.scale))
                #expect(ref.width == spec.width * ref.scale)
                #expect(ref.height == spec.height * ref.scale)
                #expect(ref.path == "/component-center/v1/assets/\(ref.sha256).png")
                let encoded = try #require(vectors.files[ref.sha256])
                let buffer = try #require(Data(base64Encoded: encoded))
                #expect(buffer.count == ref.bytes && buffer.count <= spec.limit)
                let digest = SHA256.hash(data: buffer).map { String(format: "%02x", $0) }.joined()
                #expect(digest == ref.sha256)
                _ = try CenterArtwork.checkPNG(buffer, width: ref.width, height: ref.height)
            }
        }
    }
}
