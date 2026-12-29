import Foundation

/// Source boundaries are proposals for review. No text is approved here.
package enum ComparisonLayout {
    package enum Footer { case absent, ambiguous, common(Int) }

    package static func sections(_ text: String, footer: (String, [NSRange]) -> Footer = { _, _ in .absent }) -> (parts: [String], evidence: Range<Int>) {
        let empty = ([String](), 0..<0)
        guard text.utf8.count <= 32_768, !text.utf8.contains(0),
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return empty }
        let original = ([text], 0..<0)
        let value = text as NSString
        let all = NSRange(location: 0, length: value.length)
        func matches(_ pattern: String) -> [NSRange] {
            guard let expression = try? NSRegularExpression(pattern: pattern) else { return [] }
            return expression.matches(in: text, range: all).map { $0.range(at: 1) }
        }
        let boundary = #"(?:^|[\r\n。；;:：!?！？|，,]|[.][ \t]+)[ \t]*"#
        let list = #"(?:[-*•][ \t]+|#{1,5}[ \t]+)?"#
        let stem = #"(?:(?i:vendor|supplier|quote|offer|quotation|project|source|material|bid|record|option|case|plan|proposal|document|team|contract|report|item)[ \t]+|报价单?|供应商|项目|资料|材料|文档|方案|记录|报告|合同|团队|标书|来源)"#
        let index = #"(?:[A-Z甲乙丙丁一二三四五六七八九十]|\d{1,2})"#
        let mark = #"(?:[【\[(（]?[ \t]*"# + index + #"[ \t]*[】\])）]?)"#
        let name = #"(?:\p{L}[\p{L}\d_-]{0,24})"#
        let end = #"(?=[ \t]*(?:[，,:：=、.。|（(【\-—\r\n]|$)|[ \t]+(?i:rev(?:ision)?|v\d|version|报价|修订))"#
        let numbered = #"(?:\d{1,2}[.、)][ \t]+|[①②③④⑤⑥⑦⑧])"#
        let label = "(?:" + stem + "[ \t]*(?:" + mark + "|" + name + ")" + end +
            "|" + index + "(?:方|组|队|公司|号|家|厂商|报价单?|方案)" + end +
            "|" + mark + #"(?=[ \t]*[:：=、\r\n]|[ \t]*$)"# +
            #"|[【\[(（]"# + index + #"[】\])）]|"# + numbered + ")"
        // Recognize structural line headings before looking for inline keys.
        // A bracketed first document and named later documents belong in
        // the same menu. Do not leak the former as a shared preamble.
        let line = #"(?:^|[\r\n])[ \t]*"#
        let heading = #"(?:#{1,6}[ \t]+[^\r\n]{1,96}|【[^】\r\n]{1,64}】|\[[^\]\r\n]{1,64}\](?!\()|[A-Z][.)][ \t]+)"#
        let estimate = #"(?i:(?:first|second)[ \t]+(?:estimate|quote|offer|proposal))"# + end
        let strong = matches(line + "(" + heading + "|" + list + "(?:" + estimate + "|" + label + "))")
        var records = strong.count >= 2 ? strong : matches(boundary + "(" + list + label + ")")
        if records.count < 2 && strong.count == 1 { records = strong }
        if records.count < 2 {
            // Revisions are row headers only at the start of a line. Dates,
            // labels after commas and "replaces Rev …" remain part of the
            // row. A revision field inside a named source stays inside it.
            let revision = #"(?:(?i:(?:rev(?:ision)?\.?|version)(?=[ \t\d#:：])|v(?=\d))|修订(?:号|版)?|版本)[ \t]*[#：:]?[ \t]*[A-Za-z0-9一二三四五六七八九十][A-Za-z0-9._-]{0,18}(?=[ \t,，:：|（(、—\-]|$)"#
            let headers = matches(#"(?:^|[\r\n])[ \t]*("# + list + revision + ")")
            if headers.count > 1 {
                // A lone document heading containing multiple revision fields
                // must not turn its body or heading into a shared instruction.
                guard strong.isEmpty || headers.first?.location == strong.first?.location else { return empty }
                records = headers
            }
        }
        if records.count < 2 && strong.isEmpty {
            // Parallel rows need a repeated shape, not just a separator.
            // Prefer explicit headings over fields inside their sections.
            let field = #"(?:(?i:rev(?:ision)?|version|tax|tax rate|price|unit price|budget|shared budget|total|amount|quantity|cost|freight|title|date|name|owner|status|notes?|fields?|scope|limit|deadline|instructions?|requirements?)|版本|修订号?|税率?|单价|价格|数量|运费|总价|金额|预算|共同预算|要求|说明|限制|日期|截止时间|标题|姓名)"#
            let keyed = boundary + "(" + list + "(?!" + field + #"[ \t]*[:：=])"# +
                name + #"(?:[ \t]+(?i:rev(?:ision)?)[ \t]*\d+)?[ \t]*[:：=])"#
            let labels = matches(keyed)
            let ratio = matches(boundary + #"([A-Z][\p{L}-]{1,32}[ \t]+\p{L}{2,24}[ \t]+\d+(?:\.\d+)?[ \t]+(?:of|out of)[ \t]+\d+)"#)
            if labels.count > 1 { records = labels }
            else if ratio.count > 1 { records = ratio }
        }
        if records.isEmpty {
            // A paragraph break, unlike a sentence or decimal point, is an
            // explicit layout boundary. Require at least two separate blocks
            // of data after a preamble. Ambiguous long blocks stay with the
            // parent, never included wholesale in a document or table job.
            let paragraphs = matches(#"(?:\r?\n[ \t]*){2,}([^\s])"#)
            if paragraphs.count >= 2 {
                for (n, marker) in paragraphs.enumerated() {
                    let stop = n + 1 == paragraphs.count ? value.length : paragraphs[n + 1].location
                    let raw = value.substring(with: NSRange(location: marker.location, length: stop - marker.location))
                    guard raw.contains(/\d/) || raw.split(whereSeparator: \.isNewline).count >= 2 else { return empty }
                    records.append(marker)
                }
                guard records.count >= 2 else { return empty }
            }
        }
        // An unparsed quoted or fenced first source must never become a
        // common preamble just because later headings were recognised.
        let preamble = value.substring(to: records.first?.location ?? value.length)
        let quoted = preamble.split(whereSeparator: \.isNewline).filter { row in
            let line = row.trimmingCharacters(in: .whitespaces)
            return line.hasPrefix(">") || line.hasPrefix("~~~") || line.hasPrefix(String(repeating: "\u{60}", count: 3))
                || (line.contains(/^[“「『‘"']/) && line.contains(/[:：=\d]/))
        }
        guard quoted.isEmpty || (records.isEmpty && quoted.count == 1) else { return empty }
        guard (records.count > 1 || !strong.isEmpty), let first = records.first else {
            // Repeated unlabelled lines cannot be represented by this menu.
            // A valid shared question otherwise keeps its exact byte sequence.
            return text.split(whereSeparator: \.isNewline).count > 12 ? empty : original
        }
        guard records.count <= 12 else { return empty }
        // Source membership is fixed before any projection, citation or
        // goal check. A line or sentence that happens to look like a user
        // constraint is still part of the final document.
        let endOfRecords: Int
        switch footer(text, records) {
        case .ambiguous: return empty
        case .common(let position): endOfRecords = position
        case .absent: endOfRecords = value.length
        }
        func part(from start: Int, to end: Int) -> String {
            value.substring(with: NSRange(location: start, length: end - start))
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let prefix = part(from: 0, to: first.location)
        var parts = prefix.isEmpty ? [] : [prefix]
        let start = parts.count
        for (position, marker) in records.enumerated() {
            let stop = position + 1 == records.count ? endOfRecords : records[position + 1].location
            parts.append(part(from: marker.location, to: stop))
        }
        let evidence = start..<parts.count
        if endOfRecords < value.length { parts.append(part(from: endOfRecords, to: value.length)) }
        return (parts, evidence)
    }
}
