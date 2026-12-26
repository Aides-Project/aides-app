import AidesCore
import CryptoKit
import Foundation
import Testing
import zlib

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

    @Test func requiresExactScanlinesAndOneCompleteStream() throws {
        // Recompute the chunk CRC even for invalid payloads to exercise inflation.
        func word(_ value: Int) -> Data {
            withUnsafeBytes(of: UInt32(value).bigEndian) { Data($0) }
        }
        func chunk(_ type: String, _ payload: Data) -> Data {
            let bytes = Data(type.utf8) + payload
            let crc = bytes.withUnsafeBytes {
                crc32(0, $0.bindMemory(to: Bytef.self).baseAddress, uInt($0.count))
            }
            return word(payload.count) + bytes + word(Int(crc))
        }
        func deflate(_ raw: Data) throws -> Data {
            var size = compressBound(uLong(raw.count))
            var result = Data(count: Int(size))
            let status = result.withUnsafeMutableBytes { output in
                raw.withUnsafeBytes { input in
                    compress(output.bindMemory(to: Bytef.self).baseAddress, &size,
                             input.bindMemory(to: Bytef.self).baseAddress, uLong(input.count))
                }
            }
            try #require(status == Z_OK)
            return result.prefix(Int(size))
        }
        func image(_ stream: Data) -> Data {
            let signature = Data([137, 80, 78, 71, 13, 10, 26, 10])
            let header = word(72) + word(72) + Data([8, 6, 0, 0, 0])
            return signature + chunk("IHDR", header) + chunk("IDAT", stream.prefix(1))
                + chunk("IDAT", stream.dropFirst()) + chunk("IEND", Data())
        }
        let stride = 1 + 72 * 4
        let raw = Data(count: 72 * stride)
        let good = try deflate(raw)
        let slice = (Data([0]) + image(good)).dropFirst()
        _ = try CenterArtwork.checkPNG(slice, width: 72, height: 72)

        var badFilter = raw
        badFilter[71 * stride] = 5
        let invalid = try [
            deflate(raw + Data(count: stride)), deflate(raw + Data([0])),
            deflate(raw.dropLast()), deflate(badFilter), good.dropLast(),
            good + Data([0]), good + good
        ]
        for stream in invalid {
            #expect(throws: StorageError.self) {
                try CenterArtwork.checkPNG(image(stream), width: 72, height: 72)
            }
        }
    }

    @Test func acceptsPackedAdam7Rows() throws {
        // 5×3 one-bit grayscale. Empty passes contribute no filter byte.
        let bytes = try #require(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAUAAAADAQAAAAEESsjDAAAADElEQVR4nGNoYECCABiOA4FukCfHAAAAAElFTkSuQmCC"))
        _ = try CenterArtwork.checkPNG(bytes, width: 5, height: 3)
    }
}
