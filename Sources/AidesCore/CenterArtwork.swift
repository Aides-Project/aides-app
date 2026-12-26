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
        var compressed = Data()
        var lastIDATEnd: Int?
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
            } else if kind == "IDAT" {
                guard lastIDATEnd == nil || lastIDATEnd == offset else { throw failure }
                compressed.append(bytes[(offset + 8)..<(offset + 8 + length)])
                lastIDATEnd = offset + length + 12
            } else if kind == "IEND" {
                guard length == 0, offset + 12 == bytes.endIndex else { throw failure }
                end = true
            } else if !["PLTE","tRNS","sRGB","gAMA","cHRM","pHYs","bKGD","sBIT"].contains(kind) {
                throw failure
            }
            offset += length + 12
        }
        guard end, !compressed.isEmpty else { throw failure }
        try checkScanlines(compressed, header: bytes.dropFirst(24).prefix(5), width: width, height: height)
        guard let source = CGImageSourceCreateWithData(bytes as CFData,nil),
              CGImageSourceGetCount(source) == 1,
              let image = CGImageSourceCreateImageAtIndex(source,0,[kCGImageSourceShouldCacheImmediately:true] as CFDictionary),
              CGImageSourceGetStatusAtIndex(source,0) == .statusComplete,
              image.width == width, image.height == height else { throw failure }
        return image
    }

    // ImageIO can report a complete image even with extra decompressed rows.
    // Bound inflation to a single scanline and require one exact zlib stream.
    private static func checkScanlines(_ data: Data, header: Data, width: Int, height: Int) throws {
        let i = header.startIndex
        let depth = Int(header[i])
        let channels: Int
        switch (header[i + 1], depth) {
        case (0, 1), (0, 2), (0, 4), (0, 8), (0, 16), (3, 1), (3, 2), (3, 4), (3, 8): channels = 1
        case (2, 8), (2, 16): channels = 3
        case (4, 8), (4, 16): channels = 2
        case (6, 8), (6, 16): channels = 4
        default: throw failure
        }
        guard header[i + 2] == 0, header[i + 3] == 0, header[i + 4] <= 1 else { throw failure }

        // Each nonempty Adam7 pass has its own byte-aligned, filtered rows.
        let passes = header[i + 4] == 0 ? [(0, 0, 1, 1)] : [
            (0, 0, 8, 8), (4, 0, 8, 8), (0, 4, 4, 8), (2, 0, 4, 4),
            (0, 2, 2, 4), (1, 0, 2, 2), (0, 1, 1, 2)
        ]
        var rows = [Int]()
        for (x, y, dx, dy) in passes where x < width && y < height {
            let columns = (width - x + dx - 1) / dx
            let size = 1 + (columns * channels * depth + 7) / 8
            rows.append(contentsOf: repeatElement(size, count: (height - y + dy - 1) / dy))
        }

        var stream = z_stream()
        guard inflateInit_(&stream, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else { throw failure }
        defer { inflateEnd(&stream) }
        var row = Data(count: 2 + (width * channels * depth + 7) / 8)
        try data.withUnsafeBytes { input in
            stream.next_in = UnsafeMutablePointer(mutating: input.bindMemory(to: Bytef.self).baseAddress)
            stream.avail_in = uInt(input.count)
            try row.withUnsafeMutableBytes { (output: UnsafeMutableRawBufferPointer) in
                for (index, size) in rows.enumerated() {
                    let last = index == rows.count - 1
                    stream.next_out = output.bindMemory(to: Bytef.self).baseAddress
                    // A spare byte lets zlib consume the trailer and exposes excess output.
                    stream.avail_out = uInt(last ? size + 1 : size)
                    let status = inflate(&stream, last ? Z_FINISH : Z_NO_FLUSH)
                    guard status == (last ? Z_STREAM_END : Z_OK),
                          stream.avail_out == (last ? 1 : 0), output[0] <= 4 else { throw failure }
                }
            }
        }
        guard stream.avail_in == 0 else { throw failure }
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
