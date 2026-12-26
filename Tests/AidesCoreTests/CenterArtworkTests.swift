import AidesCore
import Foundation
import ImageIO
import Testing

struct CenterArtworkTests {
    private struct Vectors: Decodable {
        struct Broken: Decodable {
            let name: String
            let base64: Data
        }
        struct Manifest: Decodable {
            struct Entry: Decodable {
                let png: String
                let sha256: String
                let width: Int
                let height: Int
            }
            let entries: [Entry]
        }
        let valid: String
        let files: [String: Data]
        let broken: [Broken]
    }

    @Test func sharedArtworkVectorsAndPNGCompatibility() throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().appending(path: "Fixtures/ComponentArtwork/vectors.json")
        let decoder = JSONDecoder()
        let vectors = try decoder.decode(Vectors.self, from: Data(contentsOf: url))
        let manifest = try decoder.decode(Vectors.Manifest.self, from: Data(vectors.valid.utf8))
        #expect(manifest.entries.count >= 2)
        for entry in manifest.entries {
            let png = try #require(vectors.files[entry.png])
            let webp = try #require(vectors.files[entry.sha256])
            let old = try CenterArtwork.checkPNG(png, width: entry.width, height: entry.height)
            let new = try CenterArtwork.checkWebP(webp, width: entry.width, height: entry.height)
            #expect(old.width == new.width && old.height == new.height)
            #expect(throws: StorageError.self) {
                try CenterArtwork.checkWebP(png, width: entry.width, height: entry.height)
            }
            #expect(throws: StorageError.self) {
                try CenterArtwork.checkPNG(webp, width: entry.width, height: entry.height)
            }
        }
        #expect(!vectors.broken.isEmpty)
        for example in vectors.broken {
            #expect(throws: StorageError.self, "\(example.name)") {
                try CenterArtwork.checkWebP(example.base64, width: 128, height: 128)
            }
        }
    }

    // 2×2 swatches encoded by sharp. VP8L contains 50% alpha and odd-length padding.
    private let lossless = Data(base64Encoded: "UklGRh4AAABXRUJQVlA4TBEAAAAvAUAAEAfQllIUqYCBiOh/AAA=")!
    private let lossy = Data(base64Encoded:
        "UklGRj4AAABXRUJQVlA4IDIAAAAQAgCdASoCAAIAAAACJQBOl0A/AD8AAHkAAP7/uIiH/vYLBOff+t3/7WgODVf6NwAAAA==")!

    @Test func decodesActualPixelsFromSlices() throws {
        for (bytes, alpha) in [(lossless, 128), (lossy, 255)] {
            let slice = (Data([9]) + bytes).dropFirst()
            let image = try CenterArtwork.checkWebP(slice, width: 2, height: 2)
            let context = try #require(CGContext(
                data: nil, width: 2, height: 2, bitsPerComponent: 8, bytesPerRow: 8,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ))
            context.draw(image, in: CGRect(x: 0, y: 0, width: 2, height: 2))
            let pixels = try #require(context.data).assumingMemoryBound(to: UInt8.self)
            for offset in stride(from: 3, to: 16, by: 4) { #expect(Int(pixels[offset]) == alpha) }
        }
    }

    @Test func rejectsLossyIllustration() throws {
        let opaque = try #require(Data(base64Encoded:
            "UklGRmAAAABXRUJQVlA4IFQAAAAQBgCdASqAAIAAPgkCgUCBBAAAEJaW7hdJlwAAE9wEdgXw22RzsC+G2yOdgXw22RzsC+G2yOdgXpgA/v/34JD//89M/rb+P/Mz/6+AKeJAAAAAAAA="))
        #expect(throws: StorageError.self) { try CenterArtwork.checkWebP(opaque, width: 128, height: 128) }
    }

    @Test func rejectsMalformedContainersAndExtraChunks() {
        for bytes in [lossless, lossy] {
            for end in 0..<bytes.count {
                #expect(throws: StorageError.self) {
                    try CenterArtwork.checkWebP(bytes.prefix(end), width: 2, height: 2)
                }
            }
            for chunk in ["VP8X", "ANIM", "ANMF", "ICCP", "EXIF", "XMP ", "VP8 ", "VP8L"] {
                var extra = bytes + Data(chunk.utf8) + Data(repeating: 0, count: 4)
                extra[4] += 8
                #expect(throws: StorageError.self) { try CenterArtwork.checkWebP(extra, width: 2, height: 2) }
            }
            for (w, h) in [(2, 1), (1, 2), (0, 0), (1793, 1), (1, 513), (Int.max, Int.min)] {
                #expect(throws: StorageError.self) { try CenterArtwork.checkWebP(bytes, width: w, height: h) }
            }
        }
        let oversized = lossless + Data(repeating: 0, count: 3 * 1024 * 1024)
        #expect(throws: StorageError.self) { try CenterArtwork.checkWebP(oversized, width: 2, height: 2) }
    }

    @Test func rejectsInvalidFrameAndBrokenPayloadEvenWithMatchingLengths() {
        for (bytes, offsets) in [(lossless, [0, 4, 8, 12, 16, 19, 20, 21, 24, 37]),
                                 (lossy, [20, 22, 23, 26, 29])] {
            for i in offsets {
                var invalid = bytes
                invalid[i] ^= 0xff
                #expect(throws: StorageError.self, "byte \(i)") {
                    try CenterArtwork.checkWebP(invalid, width: 2, height: 2)
                }
            }
        }
        // RIFF and frame headers remain valid even though both streams are truncated.
        for (bytes, length) in [(lossless, 30), (lossy, 54)] {
            var truncated = bytes.prefix(length)
            truncated[4] = UInt8(length - 8)
            truncated[16] = UInt8(length - 20)
            #expect(throws: StorageError.self) { try CenterArtwork.checkWebP(truncated, width: 2, height: 2) }
        }
    }
}
