import AidesCore
import Foundation

/// A query scans a bounded number of complete records. All predicates run on
/// the display projection, so a search cannot probe a suppressed field.
struct LogFilter: Codable, Sendable {
    let level: String
    let source: String
    let keyword: String
    let from: Date?
    let to: Date?
    let limit: Int

    init(_ input: CJ) throws {
        func term(_ key: String) throws -> String {
            guard let raw = (input[key] ?? .string("")).stringValue, raw.utf8.count <= 128,
                  ComponentContentText.safe(raw, multiline: false) else { throw ComponentAdapterError.invalid }
            return raw.trimmingCharacters(in: .whitespaces)
        }
        func date(_ key: String) throws -> Date? {
            let text = try term(key)
            if text.isEmpty { return nil }
            guard let value = LogLine.timestamp(text) else { throw ComponentAdapterError.invalid }
            return value
        }
        let name = try term("level").lowercased()
        level = name == "all" ? "" : LogLine.normalize(name)
        guard name.isEmpty || name == "all" || !level.isEmpty,
              let count = (input["limit"] ?? .int(50)).intValue, (1...100).contains(count) else {
            throw ComponentAdapterError.invalid
        }
        limit = count
        source = try term("source")
        keyword = try term("keyword")
        from = try date("from")
        to = try date("to")
        if let from, let to, from > to { throw ComponentAdapterError.invalid }
    }

    func matches(_ line: LogLine) -> Bool {
        if !level.isEmpty && level != line.level { return false }
        if !source.isEmpty && line.source.range(of: source, options: [.caseInsensitive,.literal]) == nil { return false }
        if !keyword.isEmpty && line.message.range(of: keyword, options: [.caseInsensitive,.literal]) == nil { return false }
        if from != nil || to != nil {
            guard let date = LogLine.timestamp(line.time) else { return false }
            if let from, date < from { return false }
            if let to, date > to { return false }
        }
        return true
    }
}

struct LogLine: Sendable {
    static let maximum = 4096
    let time: String
    let level: String
    let source: String
    let message: String

    static func timestamp(_ text: String) -> Date? {
        guard (20...35).contains(text.utf8.count),
              text.wholeMatch(of: /\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d(?:\.\d{1,9})?(?:Z|[+-]\d\d:\d\d)/) != nil else {
            return nil
        }
        return try? Date.ISO8601FormatStyle(includingFractionalSeconds: text.contains(".")).parse(text)
    }

    static func normalize(_ raw: String) -> String {
        switch raw.lowercased() {
        case "trace","debug","info","warn","error","fatal": raw.lowercased()
        case "warning": "warn"
        case "err": "error"
        case "critical","panic": "fatal"
        default: ""
        }
    }

    // Whole-field redaction prevents exposing the tail of quoted, escaped,
    // or space-separated credentials. No caller-controlled expression.
    private static let sensitive = try! NSRegularExpression(pattern:
        #"(?i)(?:bearer|basic\s|auth(?:orization)?\s*[:=]|cookie|token|pass(?:word|wd|code)|secret|api[_ -]?key|credential|signature|private[_ -]?key|session|headers?|connection[_ -]?string|dsn\b|data source|://|@|/Users/|/private/|[\w-]{22,}|(?:\d{1,3}\.){3}\d{1,3}|(?:\d[ -]?){8}|[:=]|\b(?:user(?:name|id)?|email|e-mail|address|phone|mobile|ssn|name|customer|recipient|sender|contact|otp|ip|uid)\b|\b(?:sk-|gh[pousr]_|github_pat_|AKIA|ASIA|xox[baprs]-)|验证码|密码|电话|地址|姓名|邮箱|手机|密钥|用户|令牌)"#)

    private static func mask(_ raw: String) -> String {
        let field = raw.precomposedStringWithCompatibilityMapping
        guard field.utf8.count <= maximum, ComponentContentText.safe(field, multiline: false),
              !field.contains("\\"), !field.contains("%"), !field.contains("{"),
              sensitive.firstMatch(in: field, range: NSRange(field.startIndex..., in: field)) == nil else {
            return "[redacted]"
        }
        return field
    }

    init?(_ bytes: Data) {
        guard bytes.count <= Self.maximum, var raw = String(data: bytes, encoding: .utf8) else { return nil }
        if raw.last == "\r" { raw.removeLast() }
        if raw.first == "\u{feff}" { raw.removeFirst() }
        let text = raw.replacingOccurrences(of: "\t", with: " ").trimmingCharacters(in: .whitespaces)
        guard ComponentContentText.safe(text, multiline: false) else { return nil }
        if text.hasPrefix("{") || text.hasPrefix("[{") {
            // Never stringify an unknown JSON field or fall back to raw JSON.
            guard let json = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String:Any] else { return nil }
            func first(_ keys: String...) -> String {
                keys.lazy.compactMap { json[$0] as? String }.first ?? ""
            }
            let stamp = first("timestamp","time","@timestamp","ts")
            time = Self.timestamp(stamp) == nil ? "" : stamp
            level = Self.normalize(first("level","severity","lvl"))
            source = Self.mask(first("source","logger","service"))
            message = Self.mask(first("message","msg"))
        } else {
            // 2026-01-01T00:00:00Z ERROR [build] failed
            var rest = text[...]
            func take() -> String {
                let token = rest.prefix(while: { !$0.isWhitespace })
                rest = rest.dropFirst(token.count).drop(while: \.isWhitespace)
                return String(token).trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
            }
            let stamp = take()
            if Self.timestamp(stamp) != nil { time = stamp }
            else { time = ""; rest = text[...] }
            let before = rest
            level = Self.normalize(take())
            if level.isEmpty { rest = before }
            if rest.first == "[", rest.prefix(while: { !$0.isWhitespace }).last == "]" {
                source = Self.mask(take())
            } else { source = "" }
            message = Self.mask(String(rest))
        }
    }
}

struct LogWindow {
    static let capacity = 256 << 10
    struct Position: Codable, Sendable {
        var offset = 0
        var number = 1
        var discarding = false
    }
    struct Entry {
        let number: Int
        let range: Range<Int>
        let line: LogLine
    }

    private(set) var rows = [Entry]()
    private(set) var next: Position
    private(set) var more = false
    private(set) var partial = false

    /// bytes starts at position.offset. A tail read can start inside a record.
    /// Never decode the first fragment, an oversized line, or an unfinished
    /// record (including a credential or UTF-8 scalar split across appends).
    init(bytes: Data, position: Position, size: Int, filter: LogFilter, tail: Int? = nil) throws {
        guard bytes.count <= Self.capacity, position.offset >= 0,
              size >= bytes.count, position.offset <= size - bytes.count else { throw ComponentAdapterError.limit }
        next = position
        var start = bytes.startIndex
        let end = position.offset + bytes.count
        var consumed = 0
        if let tail {
            guard (1...200).contains(tail), end == size else { throw ComponentAdapterError.invalid }
            // Work backwards on bytes only. The number of rows parsed is bounded.
            var count = 0, previous = bytes.endIndex
            while previous > start, let lf = bytes[start..<previous].lastIndex(of: 10) {
                count += 1
                if count > tail {
                    start = lf + 1
                    next.discarding = false
                    break
                }
                previous = lf
            }
            if position.offset > 0 {
                next.number = 0
                if start == bytes.startIndex { next.discarding = true; partial = true }
            } else {
                next.number += bytes[..<start].count(where: { $0 == 10 })
            }
            next.offset += start - bytes.startIndex
        }
        while let lf = bytes[start...].firstIndex(of: 10) {
            try Task.checkCancellation()
            let range = next.offset..<(position.offset + lf - bytes.startIndex)
            if !next.discarding, range.count <= LogLine.maximum, let line = LogLine(bytes[start..<lf]) {
                if filter.matches(line) {
                    rows.append(Entry(number: next.number, range: range, line: line))
                }
            } else { partial = true }
            next.offset = range.upperBound + 1
            if next.number > 0 { next.number += 1 }
            next.discarding = false
            start = lf + 1
            consumed += 1
            if tail == nil && (rows.count >= filter.limit || consumed >= 512) {
                more = next.offset < size
                return
            }
        }
        if start < bytes.endIndex || next.discarding {
            partial = true
            if next.discarding || bytes.endIndex - start > LogLine.maximum {
                next.offset = end
                next.discarding = true
            }
        }
        more = end < size
    }
}
