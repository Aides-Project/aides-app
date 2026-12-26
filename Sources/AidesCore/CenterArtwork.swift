import Foundation
import ImageIO
import zlib

/// Both sides of a paired session validate the same bounded, static artwork formats.
public enum CenterArtwork {
    private static let failure = StorageError("Invalid component artwork.")
    public static let artwork: [String: (width: Int, height: Int, limit: Int)] = [
        "color": (72, 72, 128 * 1024), "mono": (24, 24, 128 * 1024),
        "illustration": (128, 128, 384 * 1024), "banner": (896, 256, 3 * 1024 * 1024)
    ]

    /// Check IHDR before invoking the platform decoder. Reject animation, extra
    /// streams and compressed metadata, including a tiny image with huge tags.
    public static func checkPNG(_ bytes: Data, width: Int, height: Int) throws -> CGImage {
        guard (1...1792).contains(width), (1...512).contains(height), bytes.count <= 3 * 1024 * 1024,
              bytes.starts(with:[137,80,78,71,13,10,26,10]) else { throw failure }
        func uint(_ start: Int) -> Int {
            bytes[start..<(start + 4)].reduce(0) { $0 * 256 + Int($1) }
        }
        var offset = bytes.startIndex + 8
        var end = false
        var chunks = 0
        while bytes.endIndex - offset >= 12 {
            chunks += 1
            let length = uint(offset)
            guard chunks <= 1024, length <= bytes.endIndex - offset - 12 else { throw failure }
            let crc = bytes[(offset+4)..<(offset+8+length)].withUnsafeBytes {
                crc32(0, $0.bindMemory(to: Bytef.self).baseAddress, uInt($0.count))
            }
            guard crc == uint(offset + 8 + length) else { throw failure }
            let kind = String(decoding:bytes[(offset+4)..<(offset+8)],as:UTF8.self)
            if offset == bytes.startIndex + 8 {
                guard kind == "IHDR", length == 13, uint(offset + 8) == width, uint(offset + 12) == height else { throw failure }
            } else if kind == "IEND" {
                guard length == 0, offset + 12 == bytes.endIndex else { throw failure }
                end = true
            } else if !["PLTE","tRNS","IDAT","sRGB","gAMA","cHRM","pHYs","bKGD","sBIT"].contains(kind) {
                throw failure
            }
            offset += length + 12
        }
        guard end, let source = CGImageSourceCreateWithData(bytes as CFData,nil),
              CGImageSourceGetCount(source) == 1,
              let image = CGImageSourceCreateImageAtIndex(source,0,[kCGImageSourceShouldCacheImmediately:true] as CFDictionary),
              CGImageSourceGetStatusAtIndex(source,0) == .statusComplete,
              image.width == width, image.height == height else { throw failure }
        return image
    }
}

extension CenterArtwork {
    /// Accept the encoder's simple WebP profile only. A single padded VP8 or
    /// VP8L chunk occupies the entire RIFF body. VP8X, animation, metadata,
    /// additional streams and unknown chunks never reach the decoder.
    public static func checkWebP(_ bytes: Data, width: Int, height: Int) throws -> CGImage {
        guard (1...1792).contains(width), (1...512).contains(height),
              (26...3 * 1024 * 1024).contains(bytes.count) else { throw failure }

        // Only lossless derivations are permitted at the illustration sizes.
        if width == height, width == 128 || width == 256 {
            guard bytes.count <= 384 * 1024, bytes.dropFirst(12).starts(with: "VP8L".utf8) else { throw failure }
        }
        let start = bytes.startIndex
        func littleEndian(_ offset: Int, _ count: Int) -> Int {
            let index = start + offset
            return bytes[index..<(index + count)].reversed().reduce(0) { $0 * 256 + Int($1) }
        }
        let size = littleEndian(16, 4)
        guard bytes.starts(with: "RIFF".utf8), littleEndian(4, 4) == bytes.count - 8,
              bytes.dropFirst(8).starts(with: "WEBP".utf8),
              size + size % 2 == bytes.count - 20,
              size % 2 == 0 || bytes.last == 0 else { throw failure }

        if bytes.dropFirst(12).starts(with: "VP8L".utf8) {
            let header = littleEndian(21, 4)
            guard size > 5, bytes[start + 20] == 0x2f, header >> 29 == 0,
                  (header & 0x3fff) + 1 == width,
                  ((header >> 14) & 0x3fff) + 1 == height else { throw failure }
        } else {
            // Visible keyframe, valid profile, no dimension scaling. Require
            // space for both the first partition and the residual data.
            let tag = littleEndian(20, 3)
            guard bytes.dropFirst(12).starts(with: "VP8 ".utf8), size > 10,
                  tag & 0x19 == 0x10, (1..<(size - 10)).contains(tag >> 5),
                  littleEndian(23, 3) == 0x2a019d,
                  littleEndian(26, 2) == width, littleEndian(28, 2) == height else { throw failure }
        }

        let options = [kCGImageSourceShouldCacheImmediately: true] as CFDictionary
        guard let source = CGImageSourceCreateWithData(bytes as CFData, nil),
              CGImageSourceGetCount(source) == 1,
              let image = CGImageSourceCreateImageAtIndex(source, 0, options),
              CGImageSourceGetStatus(source) == .statusComplete,
              CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete,
              image.width == width, image.height == height else { throw failure }

        // ImageIO can report a complete image but silently return a zeroed
        // surface for a broken stream. Published artwork must have content.
        guard let pixels = image.dataProvider?.data as Data?,
              pixels.count == image.bytesPerRow * height,
              pixels.contains(where: { $0 != 0 }) else { throw failure }
        return image
    }
}
