import Foundation

/// Times are seconds on the selected source, without playback-rate guesses.
struct MaterialTime: Equatable, Sendable {
    let start: Double
    let end: Double

    var point: Bool { start == end }
    var label: String { point ? Self.format(start) : Self.format(start) + "–" + Self.format(end) }

    init(_ start: Double, _ end: Double) throws {
        guard start.isFinite, end.isFinite, start >= 0, end >= start, end <= 86_400 else {
            throw SelectedMaterial.rangeError
        }
        // Normalize both cue and query before half-open comparisons. Adding
        // minutes to fractional seconds can otherwise move a boundary by 1 ulp.
        self.start = (start*1000).rounded()/1000
        self.end = (end*1000).rounded()/1000
    }

    static func format(_ seconds: Double) -> String {
        let millis = Int((seconds * 1000).rounded())
        return String(format: "%02d:%02d:%02d.%03d", millis/3600000, millis/60000%60, millis/1000%60, millis%1000)
    }

    static func parse(_ raw: String, cue: Bool = false) throws -> Double {
        let parts = raw.trimmingCharacters(in:.whitespaces).replacingOccurrences(of:",",with:".")
            .split(separator:":",omittingEmptySubsequences:false)
        guard (cue ? 2...3 : 1...3).contains(parts.count), let last = parts.last,
              let seconds = Double(last), seconds.isFinite, seconds >= 0, parts.count == 1 || seconds < 60,
              last.wholeMatch(of: /[0-9]{1,5}(?:\.[0-9]{1,3})?/) != nil else { throw SelectedMaterial.rangeError }
        var offset = 0
        for part in parts.dropLast() {
            guard part.wholeMatch(of: /[0-9]{1,2}/) != nil, let value = Int(part), value < 60 else {
                throw SelectedMaterial.rangeError
            }
            offset = offset * 60 + value
        }
        return Double(offset*60) + seconds
    }

    static func selection(_ value: String, question: String = "") throws -> Self? {
        if value.isEmpty {
            // Recognize a complete interval before considering an instant.
            // In particular the unit in "8–10 seconds" belongs to both ends.
            let seconds = #"[0-9]{1,5}(?:[.,][0-9]{1,3})?"#
            let clock = #"(?:[0-9]{1,2}:){1,2}[0-9]{2}(?:[.,][0-9]{1,3})?"#
            let unit = #"\s*(?:秒|s\b|sec(?:ond)?s?\b)"#
            let prefix = #"\bsec(?:ond)?s?\s+"#
            let join = #"\s*(?:[-–—~至到]|\bto\b|\bthrough\b)\s*"#
            let point = "(?:" + clock + "|" + seconds + unit + "|" + prefix + seconds + ")"
            let span = "(?:" + clock + join + clock + "|" +
                prefix + seconds + join + seconds + "|" +
                seconds + "(?:" + unit + ")?" + join + seconds + unit + ")"
            let pattern = #"(?<![0-9:.])(?:"# + span + "|" + point + ")(?![0-9])"
            let text = question.precomposedStringWithCompatibilityMapping.lowercased()
            // A seconds fragment may be relative to an earlier minute or
            // hour. Never treat that suffix as seconds from the beginning.
            if text.range(of:#"[0-9〇零一二三四五六七八九十百两]\s*(?:分(?:钟)?|小时|(?:h(?:ours?)?|m(?:in(?:ute)?s?)?)(?![a-z]))\s*[0-9〇零一二三四五六七八九十百两]"#,options:.regularExpression) != nil {
                throw MaterialRange.manual
            }
            // Do not select just the numeric end of a mixed-numeral interval.
            // Unsupported time expressions need a reviewed range.
            if text.range(of:#"[〇零一二三四五六七八九十百两]\s*(?:秒|分钟|(?:到|至|[-–—~])\s*[0-9〇零一二三四五六七八九十百两]+秒?)|\bsecs?\.\s*(?:to|through|[-–—~])"#,options:.regularExpression) != nil {
                throw MaterialRange.manual
            }
            guard let phrase = try MaterialRange.single(text,pattern:pattern) else {
                if text.range(of:#"(?:[0-9]\s*(?:秒|分钟|分[0-9]|hours?\b|minutes?\b|sec(?:ond)?s?\b)|\bsec(?:ond)?s?\s+[0-9]|[0-9]+:[0-9])"#,options:.regularExpression) != nil {
                    throw MaterialRange.manual
                }
                return nil
            }
            let rest = text.replacingOccurrences(of:phrase,with:"@")
            // Never accept the last endpoint of an unsupported expression.
            if rest.range(of:#"[0-9]\s*(?:minutes?\b|分钟|[-–—~至到和、,]|\b(?:and|or|to|through)\b)\s*(?:[0-9]|@)|[0-9]\s*(?:minutes?\b|分钟)|@\s*(?:[-–—~至到和、]|\b(?:and|or|to|through)\b)\s*[0-9]"#,options:.regularExpression) != nil {
                throw MaterialRange.manual
            }
            let numbers = try NSRegularExpression(pattern:clock+"|"+seconds)
                .matches(in:phrase,range:NSRange(phrase.startIndex...,in:phrase))
            let times = try numbers.map { try parse((phrase as NSString).substring(with:$0.range)) }
            guard let start = times.first, let end = times.last else { throw MaterialRange.manual }
            if times.count == 1 {
                // A point in a recording can include nearby audio. Require a
                // reviewed field for a request restricted to that instant.
                if rest.range(of:#"(?:只|仅|\bonly\b|\bjust\b)[^，。,.!?？\n]{0,32}@|@\s*(?:only\b|之前|之后|以前|以后|以内)|(?:\bbefore|\bafter|\buntil|\bfrom|从)\s*第?\s*@"#,options:.regularExpression) != nil {
                    throw MaterialRange.manual
                }
            } else if times.count != 2 || start >= end { throw MaterialRange.manual }
            return try Self(start,end)
        }
        let parts = value.split(separator:"-", omittingEmptySubsequences:false)
        guard parts.count <= 2, let a = parts.first, let b = parts.last else { throw SelectedMaterial.rangeError }
        return try Self(parse(String(a)),parse(String(b)))
    }

    func includes(_ other: Self) -> Bool {
        if point { return other.start <= start && start < other.end }
        return other.start < end && start < other.end
    }

    func crossesBoundary(_ cue: Self) -> Bool {
        includes(cue) && (cue.start < start || cue.end > end)
    }
}

struct MaterialCue: Sendable {
    static let overlap = "Overlapping subtitles are shown in full, including words outside the selected interval."
    let time: MaterialTime
    let text: String

    var line: String { "[\(time.label)] \(text)" }

    static func parse(_ data: Data, vtt: Bool) throws -> [Self] {
        let invalid = StorageError("Invalid subtitles. Check UTF-8, cue times and SRT or WebVTT format.")
        guard var content = String(data:data, encoding:.utf8), !content.contains("\0") else { throw invalid }
        if content.first == "\u{feff}" { content.removeFirst() }
        content = content.replacingOccurrences(of:"\r\n",with:"\n").replacingOccurrences(of:"\r",with:"\n")
        let groups = content.components(separatedBy:"\n\n")
        guard groups.count <= 20002, !vtt || content.hasPrefix("WEBVTT") else { throw invalid }
        var cues = [Self]()
        for (i,group) in groups.enumerated() {
            try Task.checkCancellation()
            let lines = group.split(separator:"\n").map { $0.trimmingCharacters(in:.whitespaces) }
            guard let first = lines.first else { continue }
            if vtt && ((i == 0 && !group.contains("-->")) || first == "NOTE" || first.hasPrefix("NOTE ") ||
                       first == "STYLE" || first == "REGION") { continue }
            let n = first.contains("-->") ? 0 : 1
            guard lines.count > n + 1 else { throw invalid }
            let sides = lines[n].components(separatedBy:"-->")
            guard sides.count == 2, let end = sides[1].split(whereSeparator:\.isWhitespace).first,
                  let a = try? MaterialTime.parse(sides[0],cue:true),
                  let b = try? MaterialTime.parse(String(end),cue:true),
                  b > a, a >= (cues.last?.time.start ?? 0),
                  let span = try? MaterialTime(a,b) else { throw invalid }
            let body = lines.dropFirst(n+1).joined(separator:"\n")
            guard !body.isEmpty, body.utf8.count <= 4096, !body.contains("-->") else { throw invalid }
            if let prior = cues.last, prior.time == span && prior.text == body { continue }
            cues.append(Self(time:span,text:body))
        }
        guard !cues.isEmpty else { throw invalid }
        return cues
    }

    static func chosen(_ all: [Self], time: MaterialTime?, query: String, byteLimit: Int) throws -> [Self] {
        if let time { return all.filter { time.includes($0.time) } }
        if all.reduce(0,{ $0+$1.line.utf8.count+1 }) <= byteLimit { return all }
        let hits = try MaterialRanking.hits(query, in: all.map(\.text))
        guard !all.isEmpty else { return [] }
        let anchors = hits.isEmpty ? [0,all.count/2,all.count-1] : Array(hits.prefix(6))
        var remaining = byteLimit, selected = Set<Int>()
        for i in anchors + anchors.flatMap({ [$0-1,$0+1] }) {
            guard all.indices.contains(i), !selected.contains(i) else { continue }
            let bytes = all[i].line.utf8.count+1
            if bytes <= remaining {
                remaining -= bytes
                selected.insert(i)
            }
        }
        guard !selected.isEmpty else { throw SelectedMaterial.narrow }
        return selected.sorted().map { all[$0] }
    }

    static func subtitles(_ data: Data, vtt: Bool, options: MaterialOptions) throws -> MaterialDraft {
        let start = Date()
        let cues = try parse(data,vtt:vtt)
        let time = try MaterialTime.selection(options.range,question:options.query)
        let budget = try options.previewBytes()
        let selected = try chosen(cues,time:time,query:options.query,byteLimit:min(8400,budget))
        guard selected.reduce(0,{ $0+$1.line.utf8.count+2 }) <= budget else { throw SelectedMaterial.narrow }
        var result = MaterialDraft()
        result.coverage = ["Provided \(vtt ? "WebVTT" : "SRT") · \(selected.count)/\(cues.count) cues · \(time?.label ?? "time-coded excerpts").",
            "No audio or video was inspected. Gaps are not evidence of silence. Speaker identity is unverified."]
        if selected.isEmpty { result.coverage.append("No subtitle covers the requested time.") }
        if let time, selected.contains(where:{ time.crossesBoundary($0.time) }) {
            result.coverage.append(overlap)
        }
        result.text = selected.map(\.line)
        result.timing["subtitles"] = SelectedMaterial.ms(start)
        return result
    }
}
