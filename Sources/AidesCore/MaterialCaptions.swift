@preconcurrency import AVFoundation
import Foundation

/// AVFoundation demuxes one explicitly enabled text track. Only WebVTT
/// payloads are supported. Binary metadata and other codecs are never text.
enum MaterialCaptions {
    static func payload(_ data: Data) throws -> [String] {
        guard data.count <= 65536 else { throw SelectedMaterial.narrow }
        func boxes(_ range: Range<Int>, _ visit: (String,Range<Int>) throws -> Void) throws {
            var index = range.lowerBound, count = 0
            while index < range.upperBound {
                count += 1
                guard count <= 128, range.upperBound-index >= 8 else { throw SelectedMaterial.unsupported }
                let size = data[index..<(index+4)].reduce(0) { $0*256 + Int($1) }
                guard size >= 8, size <= range.upperBound-index else { throw SelectedMaterial.unsupported }
                let name = String(decoding:data[(index+4)..<(index+8)],as:UTF8.self)
                try visit(name,(index+8)..<(index+size))
                index += size
            }
        }
        var lines = [String]()
        try boxes(data.startIndex..<data.endIndex) { tag, range in
            if tag == "vtte" { return }
            guard tag == "vttc" else { throw SelectedMaterial.unsupported }
            var seen = false
            try boxes(range) { name, bytes in
                guard name == "payl" else { return }
                guard !seen, bytes.count <= 4096, let value = String(data:data[bytes],encoding:.utf8),
                      !value.contains("\0") else { throw SelectedMaterial.unsupported }
                seen = true
                if !value.isEmpty { lines.append(value) }
            }
            guard seen else { throw SelectedMaterial.unsupported }
        }
        return lines
    }

    static func read(_ asset: AVURLAsset, track: AVAssetTrack, time: MaterialTime,
                     deadline: ContinuousClock.Instant) async throws -> [MaterialCue] {
        let formats = try await track.load(.formatDescriptions)
        guard !formats.isEmpty, formats.allSatisfy({ CMFormatDescriptionGetMediaSubType($0) == 0x77767474 })
        else { throw SelectedMaterial.unsupported }
        let reader = try AVAssetReader(asset:asset)
        reader.timeRange = CMTimeRange(start: CMTime(seconds:time.start,preferredTimescale:1000),
                                       end: CMTime(seconds:time.end,preferredTimescale:1000))
        let output = AVAssetReaderTrackOutput(track:track,outputSettings:nil)
        guard reader.canAdd(output) else { throw SelectedMaterial.unsupported }
        reader.add(output)
        guard reader.startReading() else { throw SelectedMaterial.unsupported }
        defer { reader.cancelReading() }
        var cues = [MaterialCue](), count = 0, total = 0
        while let sample = output.copyNextSampleBuffer() {
            try Task.checkCancellation()
            count += 1
            guard count <= 20000, ContinuousClock.now < deadline else { throw SelectedMaterial.narrow }
            guard let block = sample.dataBuffer else { continue }
            // Some readers also deliver preroll. Check its timing before
            // touching the payload or charging it against the text budget.
            let start = sample.presentationTimeStamp.seconds, duration = sample.duration.seconds
            guard duration > 0 else { throw SelectedMaterial.unsupported }
            let span = try MaterialTime(start,start+duration)
            guard time.includes(span) else { continue }
            guard block.dataLength <= 65536 else { throw SelectedMaterial.narrow }
            total += block.dataLength
            guard total <= 4 << 20 else { throw SelectedMaterial.narrow }
            let lines = try payload(block.dataBytes())
            for line in lines {
                if let last = cues.last, last.time == span, last.text == line { continue }
                cues.append(.init(time:span,text:line))
                guard cues.count <= 20000 else { throw SelectedMaterial.narrow }
            }
        }
        guard reader.status == .completed else { throw SelectedMaterial.unsupported }
        return cues
    }
}
