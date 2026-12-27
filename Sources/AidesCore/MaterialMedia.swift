@preconcurrency import AVFoundation
import Foundation
import Synchronization

enum MaterialMedia {
    static let video: Set<String> = ["mp4","m4v","mov"]
    static let audio: Set<String> = ["m4a","aiff","aif","wav","mp3"]
    static let unavailable = StorageError("Cannot read this local recording. Choose an unprotected clip or attach SRT or WebVTT.")
    private static let busy = Mutex(false)

    static func accepts(_ ext: String) -> Bool { video.contains(ext) || audio.contains(ext) }

    static func container(_ data: Data, _ ext: String) -> Bool {
        guard data.count >= 16 else { return false }
        let header = String(decoding:data.prefix(4),as:UTF8.self)
        let form = String(decoding:data[8..<12],as:UTF8.self)
        switch ext {
        case "wav": return header == "RIFF" && form == "WAVE"
        case "aiff","aif": return header == "FORM" && (form == "AIFF" || form == "AIFC")
        case "mp3": return header.hasPrefix("ID3") || data[0] == 0xff && data[1] & 0xe0 == 0xe0
        default: return accepts(ext) && String(decoding:data[4..<8],as:UTF8.self) == "ftyp"
        }
    }

    static func read(_ bytes: Data, ext: String, options: MaterialOptions) async throws -> MaterialDraft {
        guard container(bytes,ext) else { throw unavailable }
        let claimed = busy.withLock { inUse in
            guard !inUse else { return false }
            inUse = true
            return true
        }
        guard claimed else { throw StorageError("Recognition is busy. Try again.") }
        defer { busy.withLock { $0 = false } }
        return try await withThrowingTaskGroup(of:MaterialDraft.self) { group in
            defer { group.cancelAll() }
            group.addTask { try await process(bytes,ext:ext,options:options) }
            group.addTask {
                try await Task.sleep(for:.seconds(40))
                throw SelectedMaterial.narrow
            }
            guard let result = try await group.next() else { throw unavailable }
            return result
        }
    }

    private static func process(_ bytes:Data, ext:String, options:MaterialOptions) async throws -> MaterialDraft {
        let begin = Date(), deadline = ContinuousClock.now + .seconds(40)
        let directory = FileManager.default.temporaryDirectory.appending(path:"aides-media-"+UUID().uuidString)
        try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:false,
                                              attributes:[.posixPermissions:0o700])
        defer { try? FileManager.default.removeItem(at:directory) }
        try Task.checkCancellation()
        let url = directory.appending(path:"clip."+ext)
        try bytes.write(to:url,options:.withoutOverwriting)
        let asset = AVURLAsset(url:url,options:[
            AVURLAssetReferenceRestrictionsKey:AVAssetReferenceRestrictions.forbidAll.rawValue,
            AVURLAssetPreferPreciseDurationAndTimingKey:true
        ])
        defer { asset.cancelLoading() }
        let duration = try await asset.load(.duration).seconds
        let tracks = try await asset.load(.tracks)
        guard duration.isFinite, duration > 0, duration <= 3600, tracks.count <= 16,
              try await !asset.load(.hasProtectedContent) else { throw unavailable }
        var pictures = [AVAssetTrack](), sounds = [AVAssetTrack](), captions = [AVAssetTrack]()
        var skipped = 0
        for track in tracks {
            try Task.checkCancellation()
            guard try await track.load(.isEnabled) else { skipped += 1; continue }
            switch track.mediaType {
            case .video where video.contains(ext): pictures.append(track)
            case .audio: sounds.append(track)
            case .text,.subtitle,.closedCaption: captions.append(track)
            default: skipped += 1
            }
        }
        guard !pictures.isEmpty || !sounds.isEmpty || !captions.isEmpty else { throw unavailable }
        // The image generator cannot promise which alternate video track it
        // would render. Do not let it select a hidden one.
        if let track = pictures.first {
            guard tracks.filter({ $0.mediaType == .video }).count == 1 else { throw unavailable }
            let size = try await track.load(.naturalSize)
            let rate = try await track.load(.nominalFrameRate)
            guard size.width >= 1, size.height >= 1, size.width <= 8192, size.height <= 8192,
                  size.width*size.height <= 20_000_000, rate.isFinite, rate <= 120 else { throw unavailable }
        }
        let requested = try MaterialTime.selection(options.range, question: options.query)
        let interval: MaterialTime
        var point: Double?
        if let requested {
            guard requested.start < duration, requested.end <= duration else { throw SelectedMaterial.rangeError }
            if requested.point {
                point = requested.start
                interval = try MaterialTime(max(0,requested.start-6),min(duration,requested.start+6))
            } else { interval = requested }
        } else { interval = try MaterialTime(0,duration) }
        var result = MaterialDraft()
        result.timing["probe"] = SelectedMaterial.ms(begin)
        result.coverage = [
            "Recording \(MaterialTime.format(duration)). Review interval \(interval.label). No audio or video file sent.",
            "Keep subtitles, final speech recognition and screen text separate. Values and speakers unverified."
        ]
        if skipped > 0 { result.coverage.append("Inactive or unsupported tracks not read: \(skipped).") }
        var cues = [MaterialCue]()
        if captions.count == 1 {
            options.progress(.captions)
            let start = Date()
            do {
                cues = try await MaterialCaptions.read(asset,track:captions[0],time:interval,deadline:deadline)
                if cues.isEmpty { result.coverage.append("No subtitle text in this interval.") }
            } catch {
                try Task.checkCancellation()
                result.coverage.append("Embedded subtitles could not be read. Attach SRT or WebVTT.")
            }
            result.timing["subtitles"] = SelectedMaterial.ms(start)
        } else {
            result.coverage.append(captions.isEmpty ? "No enabled subtitles." : "Multiple subtitle tracks. Attach the desired time-coded text.")
        }
        var spoken = [MaterialCue]()
        if sounds.count == 1 && !options.language.isEmpty {
            options.progress(.speech)
            var spans = [interval]
            if interval.end-interval.start > 120 {
                if requested != nil { throw SelectedMaterial.narrow }
                let mid = duration/2
                spans = try [MaterialTime(0,32),MaterialTime(mid-16,mid+16),MaterialTime(duration-32,duration)]
                result.coverage.append("Long recording. Other speech intervals not reviewed. Select up to two minutes.")
            }
            for span in spans {
                try Task.checkCancellation()
                do {
                    guard let clip = try await MaterialSpeech.read(track:sounds[0],time:span,
                        language:options.language,directory:directory) else {
                        result.notice = .noVoice
                        result.coverage.append("On-device transcription unavailable for \(options.language). Attach SRT or WebVTT.")
                        break
                    }
                    result.timing["audioClip",default:0] += clip.exportMS
                    result.timing["speech",default:0] += clip.recognitionMS
                    result.coverage.append("Speech \(clip.language) · \(span.label). \(clip.cues.count) final segments.")
                    if clip.cues.isEmpty { result.coverage.append("No speech recognized. This does not establish silence.") }
                    spoken += clip.cues
                } catch {
                    try Task.checkCancellation()
                    result.notice = .noVoice
                    result.coverage.append("Speech not transcribed at \(span.label). Attach SRT or WebVTT.")
                }
            }
        } else if sounds.isEmpty {
            result.coverage.append("No enabled audio track.")
        } else {
            result.coverage.append(sounds.count > 1 ? "Multiple audio tracks. Select a single track in an exported clip." :
                "Audio not selected.")
        }
        let videoTimes = try pictures.isEmpty ? [] : MaterialFrames.targets(interval,point:point,
            cues:cues+spoken,query:options.query)
        let budget = try options.previewBytes(images:options.pixels ? min(3,videoTimes.count) : 0)
        let transcriptBudget = videoTimes.isEmpty ? budget : budget/2
        let amount = (cues.isEmpty || spoken.isEmpty) ? transcriptBudget : transcriptBudget/2
        for (kind,items) in [("Embedded WebVTT",cues),("Speech · local recognition",spoken)] where !items.isEmpty {
            let selected = try MaterialCue.chosen(items,time:nil,query:options.query,byteLimit:amount)
            if selected.count < items.count { result.coverage.append("\(kind) · \(selected.count)/\(items.count) included.") }
            result.text.append(kind + "\n" + selected.map(\.line).joined(separator:"\n"))
        }
        if !videoTimes.isEmpty {
            options.progress(.frames)
            let room = budget - result.text.reduce(0,{ $0+$1.utf8.count+2 })
            try await MaterialFrames.read(asset,times:videoTimes,interval:interval,options:options,
                                           budget:room,draft:&result,deadline:deadline)
        }
        try Task.checkCancellation()
        return result
    }
}
