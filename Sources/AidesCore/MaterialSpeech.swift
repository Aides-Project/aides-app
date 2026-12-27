@preconcurrency import AVFoundation
import Foundation
import Speech

enum MaterialSpeech {
    struct Clip {
        let cues: [MaterialCue]
        let language: String
        let exportMS: Int
        let recognitionMS: Int
    }

    /// Never request assets or speech permissions. Only a named, installed
    /// on-device locale can process a bounded recording selected by the user.
    static func read(track: AVAssetTrack, time: MaterialTime, language: String,
                     directory: URL) async throws -> Clip? {
        guard #available(macOS 26, *), !language.isEmpty, SpeechTranscriber.isAvailable,
              let locale = await SpeechTranscriber.supportedLocale(equivalentTo:Locale(identifier:language)),
              await SpeechTranscriber.installedLocales.contains(locale) else { return nil }
        guard time.end > time.start, time.end-time.start <= 120 else { throw SelectedMaterial.narrow }
        try Task.checkCancellation()
        let start = Date()
        let sound = AVMutableComposition()
        let range = CMTimeRange(start:CMTime(seconds:time.start,preferredTimescale:60000),
                                end:CMTime(seconds:time.end,preferredTimescale:60000))
        let available = try await track.load(.timeRange)
        let intersection = CMTimeRangeGetIntersection(range, otherRange:available)
        guard intersection.isValid, !intersection.isEmpty,
              let output = sound.addMutableTrack(withMediaType:.audio,preferredTrackID:kCMPersistentTrackID_Invalid)
        else { throw SelectedMaterial.unsupported }
        try output.insertTimeRange(intersection,of:track,at:.zero)
        let url = directory.appending(path:"sound.m4a")
        defer { try? FileManager.default.removeItem(at:url) }
        guard let export = AVAssetExportSession(asset:sound,presetName:AVAssetExportPresetAppleM4A)
        else { throw SelectedMaterial.unsupported }
        export.fileLengthLimit = 12 << 20
        try await export.export(to:url,as:.m4a)
        try Task.checkCancellation()
        let exportMS = SelectedMaterial.ms(start)
        let began = Date()
        let module = SpeechTranscriber(locale:locale,preset:.timeIndexedTranscriptionWithAlternatives)
        let analyzer = SpeechAnalyzer(modules:[module])
        let file = try AVAudioFile(forReading:url)
        let offset = intersection.start.seconds
        return try await withTaskCancellationHandler {
            try await analyzer.start(inputAudioFile:file,finishAfterFile:true)
            var cues = [MaterialCue](), total = 0
            for try await result in module.results where result.isFinal {
                try Task.checkCancellation()
                let body = String(result.text.characters).trimmingCharacters(in:.whitespacesAndNewlines)
                guard !body.isEmpty else { continue }
                total += body.utf8.count
                guard total <= 128 << 10, cues.count < 1000 else { throw SelectedMaterial.narrow }
                let first = max(time.start,offset+result.range.start.seconds)
                let last = min(time.end,offset+result.range.end.seconds)
                guard first < last else { continue }
                let span = try MaterialTime(first,last)
                if let prior = cues.last, prior.text == body, prior.time.includes(span) { continue }
                // Final system results can contain a single word. Join only
                // short, adjacent segments, keeping the original time span.
                if let prior = cues.last, span.start >= prior.time.end, span.start-prior.time.end <= 0.38,
                   span.end-prior.time.start <= 2.4, prior.text.utf8.count + body.utf8.count < 200,
                   prior.text.last.map({ !".?!。？！".contains($0) }) == true {
                    let separator = locale.language.languageCode?.identifier == "zh" ? "" : " "
                    cues[cues.count-1] = .init(time:try MaterialTime(prior.time.start,span.end),
                                               text:prior.text + separator + body)
                } else {
                    cues.append(.init(time:span,text:body))
                }
            }
            return Clip(cues:cues,language:locale.identifier,exportMS:exportMS,
                        recognitionMS:SelectedMaterial.ms(began))
        } onCancel: {
            Task { await analyzer.cancelAndFinishNow() }
        }
    }
}
