@preconcurrency import AVFoundation
import Foundation

enum MaterialFrames {
    struct Screen {
        let lines: [MaterialVision.Line]
        let size: CGSize
        var times: [Double]
        var requested: [Double]
        var first: Double { times.min() ?? 0 }
        var stamps: String { times.sorted().map(MaterialTime.format).joined(separator:", ") }
        var heading: String {
            var text = "[Frame \(stamps) · \(Int(size.width))×\(Int(size.height)), top left · OCR]"
            if !requested.isEmpty {
                text += " Requested " + requested.sorted().map(MaterialTime.format).joined(separator:", ") + "."
            }
            if lines.isEmpty { text += " No readable text." }
            return text
        }
    }

    static func record(_ lines: [MaterialVision.Line], size: CGSize, time: Double, at: Double,
                       pixels: Bool, screens: inout [Screen]) {
        // Compare the actual recognized cells and all four edges. The same
        // words in a different layout or image are a separate observation.
        let requests = abs(time-at) > 0.001 ? [at] : []
        if !pixels, !lines.isEmpty, let i = screens.firstIndex(where: { $0.size == size && $0.lines == lines }) {
            screens[i].times.append(time)
            screens[i].requested += requests
        } else {
            screens.append(.init(lines:lines,size:size,times:[time],requested:requests))
        }
    }

    static func targets(_ interval: MaterialTime, point: Double?, cues: [MaterialCue],
                        query: String) throws -> [Double] {
        if let point { return [point] }
        let start = interval.start, duration = interval.end - start
        guard duration > 0 else { throw SelectedMaterial.rangeError }
        var result = [Double]()
        func add(_ seconds: Double) {
            let at = max(start,min(seconds,interval.end-min(0.1,duration/2)))
            if result.count < 6, !result.contains(where: { abs($0-at) < min(0.32,duration/3) }) { result.append(at) }
        }
        for i in try MaterialRanking.hits(query,in:cues.map(\.text)).prefix(1) {
            let cue = cues[i]
            add(cue.time.start)
            add(cue.time.end-0.25)
        }
        // Keep an endpoint sample even for long recordings. add() clamps it
        // inside the half-open selection, without increasing the frame cap.
        for fraction in [0.0,0.5,1.0,0.25,0.75,0.4] { add(start+fraction*duration) }
        return result
    }

    static func read(_ asset: AVURLAsset, times: [Double], interval: MaterialTime,
                     options: MaterialOptions, budget: Int, draft: inout MaterialDraft,
                     deadline: ContinuousClock.Instant) async throws {
        let generator = AVAssetImageGenerator(asset:asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width:2560,height:2160)
        generator.requestedTimeToleranceAfter = .zero
        generator.requestedTimeToleranceBefore = .zero
        defer { generator.cancelAllCGImageGeneration() }
        var attempted = [String]()
        var screens = [Screen]()
        var images = [(time:Double, bytes:Data)]()
        var sampled = Set<String>()
        var unreadable = 0
        for at in times {
            try Task.checkCancellation()
            guard ContinuousClock.now < deadline else { throw SelectedMaterial.narrow }
            let began = Date()
            let image: CGImage
            let actual: CMTime
            do {
                (image,actual) = try await generator.image(at:CMTime(seconds:at,preferredTimescale:60000))
            } catch {
                try Task.checkCancellation()
                unreadable += 1
                continue
            }
            let time = actual.seconds
            // A still frame may legitimately remain visible for seconds.
            // The generator requested that exact display time. Keep its real
            // presentation timestamp and never borrow outside the interval.
            guard time.isFinite, time >= 0, time < interval.end, time >= interval.start,
                  time <= at+0.001, image.width <= 2560, image.height <= 2160 else {
                unreadable += 1
                continue
            }
            draft.timing["frame",default:0] += SelectedMaterial.ms(began)
            let stamp = MaterialTime.format(time)
            guard sampled.insert(stamp).inserted else { continue }
            attempted.append(stamp)
            let area = CGRect(x:0,y:0,width:image.width,height:image.height)
            let start = Date()
            let lines: [MaterialVision.Line]
            do {
                lines = try MaterialVision.inspect(image,region:area,deadline:deadline)
            } catch {
                try Task.checkCancellation()
                unreadable += 1
                continue
            }
            draft.timing["ocr",default:0] += SelectedMaterial.ms(start)
            record(lines, size:CGSize(width:image.width,height:image.height), time:time, at:at,
                   pixels:options.pixels, screens:&screens)
            let imageLimit = ChatImageSnapshot.maximumImageCount
            if options.pixels, images.count < imageLimit {
                let encode = Date()
                let bytes = try MaterialVision.jpeg(image,budget:ChatImageSnapshot.maximumGroupBytes / min(imageLimit,times.count))
                images.append((time,bytes))
                draft.timing["encode",default:0] += SelectedMaterial.ms(encode)
            }
        }
        // Prioritize relevant instants when selecting pixels, then present
        // those same instants in the chronological order used for OCR.
        for image in images.sorted(by:{ $0.time < $1.time }) {
            draft.images.append(("Frame " + MaterialTime.format(image.time),image.bytes))
        }
        draft.coverage.append(attempted.isEmpty ? "No video frame was read in this interval." :
            "Video sampled at \(attempted.sorted().joined(separator:", ")). Brief changes may be missing.")
        if unreadable > 0 { draft.coverage.append("Unavailable frames or OCR failures: \(unreadable).") }
        if screens.contains(where: { $0.times.count > 1 }) {
            draft.coverage.append("Repeated OCR lists distinct sample times only. Intervening frames unverified.")
        }
        draft.coverage.append(draft.images.isEmpty ? "No pixels provided. Shape and colour unverified." :
            "Only separately attached frames provide pixels. Match version and time.")
        // Reclaim space from unavailable frames, identical screens and short
        // outputs. Keep timestamps and omission notices with their own rows.
        let frames = screens.sorted { $0.first < $1.first }.map {
            (stamps: $0.stamps, heading: $0.heading, rows: MaterialVision.grouped($0.lines))
        }
        let notice = " Some rows omitted."
        var room = budget - frames.reduce(0) { $0 + $1.heading.utf8.count + 2 }
        var remaining = frames.filter { !$0.rows.isEmpty }.count
        for frame in frames {
            var text = frame.heading
            if !frame.rows.isEmpty {
                let allowance = max(0,room/remaining)
                let values = frame.rows.map(\.text)
                let shown: [Int]
                if values.joined(separator:"\n").utf8.count + 1 <= allowance {
                    shown = Array(values.indices)
                } else {
                    shown = (try? SelectedMaterial.selectedRows(values,query:options.query,
                        budget:max(0,allowance-notice.utf8.count))) ?? []
                    text += notice
                }
                for (i,index) in shown.enumerated() {
                    text += "\n" + values[index]
                    draft.locations.append(frame.stamps + " · \(i+1) · " + frame.rows[index].position)
                }
                remaining -= 1
                room -= text.utf8.count - frame.heading.utf8.count
            }
            draft.text.append(text)
        }
    }
}
