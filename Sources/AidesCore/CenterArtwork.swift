import Foundation
import ImageIO
import zlib

/// Both sides of a paired session validate the exact same bounded, static PNG format.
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
