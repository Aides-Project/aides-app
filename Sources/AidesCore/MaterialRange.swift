import Foundation

/// A draft is a suggestion for a visible preview, never authority to combine
/// several clauses. Explicit fields bypass this parser entirely.
enum MaterialRange {
    static let manual = StorageError("The requested range is unclear. Enter the exact pages or times to review.")

    static func single(_ draft: String, pattern: String) throws -> String? {
        let text = draft.precomposedStringWithCompatibilityMapping.lowercased()
        let regex = try NSRegularExpression(pattern:pattern)
        let matches = regex.matches(in:text,range:NSRange(text.startIndex...,in:text))
        guard let first = matches.first, let range = Range(first.range,in:text) else { return nil }
        let prefix = text[..<range.lowerBound]
        let tail = text[range.upperBound...]
        guard matches.count == 1, text.range(of:#"["“”‘’「」『』«»\x60]|(?:^|\s)'|'(?:\s|$)"#,options:.regularExpression) == nil,
              prefix.range(of:#"不|别|排除|跳过|忽略|除去|\b(?:not|no|except|exclude|skip|ignore|without|avoid)\b|n't\b"#,options:.regularExpression) == nil,
              tail.range(of:#"^\s*(?:[-–—至到]|(?:,|、|或|和|与|and|or|to|through)\s*\d)"#,options:.regularExpression) == nil
        else { throw manual }
        return String(text[range])
    }

    static func pages(_ draft: String, maximum: Int) throws -> [Int] {
        let digit = #"[0-9一二三四五六七八九十百零两]+"#
        let phrase = #"第\s*"# + digit + #"(?:\s*(?:[-–—至到])\s*第?\s*"# + digit + #")?\s*页"#
        let part = #"\b(?:pages?\s+|pp?\.\s*)[0-9]+(?:\s*(?:[-–—]|to|through)\s*[0-9]+)?\b"#
        guard let request = try single(draft,pattern:part+"|"+phrase) else {
            if draft.range(of:#"(?i)\b(?:pages?|pp?\.)\s*[0-9]|第\s*[0-9一二三四五六七八九十百零两]+[^。？\n]{0,12}页"#,options:.regularExpression) != nil {
                throw manual
            }
            return []
        }
        let numbers = try NSRegularExpression(pattern:digit).matches(in:request,range:NSRange(request.startIndex...,in:request))
        let values = try numbers.map { match -> Int in
            guard let range = Range(match.range,in:request) else { throw manual }
            let value = String(request[range])
            if let n = Int(value) { return n }
            let formatter = NumberFormatter()
            formatter.locale = Locale(identifier:"zh_CN")
            formatter.numberStyle = .spellOut
            guard let converted = formatter.number(from:value),formatter.string(from:converted) == value else { throw manual }
            return converted.intValue
        }
        guard let start = values.first, let end = values.last, start > 0, start <= end, end <= maximum, end-start < 12
        else { throw SelectedMaterial.rangeError }
        return Array(start...end)
    }
}
