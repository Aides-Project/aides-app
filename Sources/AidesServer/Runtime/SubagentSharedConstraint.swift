import Foundation

extension SubagentMessage {
    /// Output-only vocabulary has no budget, quantity or source literals.
    /// Parse the entire formatting slot of a compact comparison at once.
    private static func presentation(_ raw: String) -> Bool {
        let text = raw.lowercased()
        guard (1...300).contains(text.utf8.count), !text.contains(where: \.isNewline),
              text.contains(/^(?:compare|give|show|report|identify|return|which|summari[sz]e|do not)[ ]/) else { return false }
        let allowed: Set<Substring> = [
            "compare", "show", "give", "report", "identify", "return", "which", "summarize", "summarise",
            "do", "not", "buy", "anything", "write", "place", "order", "send", "contact", "vendors",
            "the", "a", "an", "and", "all", "in", "to", "for", "each", "both", "original", "their",
            "rates", "ratios", "arithmetic", "fractions", "percentages", "percent", "proportions", "sold",
            "rounded", "nearest", "whole", "decimal", "places", "branch", "performed", "better", "best",
            "offers", "quotes", "results", "prices", "costs", "totals", "after", "tax", "recommendation",
            "flag", "exception", "exceptions", "differences", "conflicts", "evidence", "calculations"
        ]
        return text.split(whereSeparator: { " .,".contains($0) }).allSatisfy { allowed.contains($0) }
    }

    private static func compactFormat(in text: String, records: [NSRange]) -> Footer {
        guard records.count == 2, let last = records.last else { return .absent }
        let value = text as NSString
        let tail = value.substring(from: last.location)
        if let metric = tail.prefixMatch(of:
            /[A-Z][\p{L}-]{1,32} \p{L}{2,24} \d+(?:\.\d+)? (?:of|out of) \d+(?: \p{L}{1,20})?[.](?: |\R)/),
           presentation(String(tail[metric.range.upperBound...])) {
            return .common(last.location + metric.range.upperBound.utf16Offset(in: tail))
        }
        if !text.contains(where: \.isNewline), let format = tail.wholeMatch(of:
            /[^:：。；;\n]{1,16}[:：]\s*\p{L}{1,32} [0-9][0-9.,]*。((?:请)?(?:最多|只|仅)(?:输出|列出|显示|给出) *(?:[1-9]|[一二三四五六七八九十]) *[行条项句]。?(?:不要写入。?)?)/) {
            return .common(last.location + format.1.startIndex.utf16Offset(in: tail))
        }
        return .absent
    }

    /// One table is a standalone named quotation followed by a priced
    /// line and optional charge lines. A free note, even a numeric one,
    /// never acts as an end marker. Both tables must be of the same kind.
    private static func tableBudget(in text: String, records: [NSRange]) -> Footer {
        guard records.count == 2, let first = records.first, let last = records.last,
              let end = text.lastIndex(where: \.isNewline) else { return .absent }
        let rowStart = text.index(after: end)
        let offset = rowStart.utf16Offset(in: text)
        let value = text as NSString
        guard offset > last.location, first.location > 0,
              value.substring(to: first.location).contains(/\b(?:compare|check|review|verify)\b|比较|对比|核对|核价/.ignoresCase())
        else { return .absent }
        let row = text[rowStart...].lowercased()
        guard let field = row.prefixMatch(of:
            /(?:(?:shared|common) (?:budget|cap)|共同(?:预算|上限))[ \t]*[:：][ \t]*(?:usd |eur |gbp |[$£€¥￥])?[0-9]{1,9}(?:\.[0-9]{1,2})?(?: 元)?(?=[.。]|$)/)
        else { return .absent }
        let format = row[field.range.upperBound...].trimmingCharacters(in: CharacterSet(charactersIn: ".。 "))
        guard format.isEmpty || presentation(format) else { return .absent }

        var ids = Set<String>()
        var shape: String?
        for (record, stop) in zip(records, [last.location, offset]) {
            guard [10, 13].contains(value.character(at: record.location - 1)) else { return .absent }
            let body = value.substring(with: NSRange(location: record.location, length: stop - record.location))
            let lines = body.trimmingCharacters(in: .newlines).lowercased()
                .split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
            guard (2...5).contains(lines.count),
                  let heading = lines[0].wholeMatch(of: /(quote |offer |报价单?)([a-z0-9甲乙一二])(?:, rev [0-9]+)?/),
                  ids.insert(String(heading.2)).inserted,
                  let price = lines[1].wholeMatch(of:
                    /\p{L}{1,40}( charges|:)? [\p{Sc}]?[0-9]{1,9}(?:\.[0-9]{1,2})?(?: (?:per \p{L}{1,18} for [0-9]{1,7} \p{L}{1,18}|[x×] [\p{Sc}]?[0-9]{1,9}(?:\.[0-9]{1,2})?))?(?: with tax [0-9]{1,3}(?:\.[0-9]+)?%)?[.]?/),
                  lines.dropFirst(2).allSatisfy({ line in
                      line.wholeMatch(of:
                        /(?:(?:tax(?: rate)?|freight|delivery|shipping|setup|discount|fee|税率|运费)[:：] [\p{Sc}]?[0-9]{1,9}(?:\.[0-9]{1,3})?%?(?: after tax| before tax)?(?:[.] |[.]?$))+/) != nil
                  }) else { return .absent }
            let schema = String(heading.1) + String(price.1 ?? "") + String(lines.count)
            guard shape == nil || shape == schema else { return .absent }
            shape = schema
        }
        return .common(offset)
    }

    /// A terminal instruction can have the same layout as a continuation
    /// inside the last document. Only transfer a closed, typed row after
    /// two top-level offers with the same row layout. Never use a free-text heading as a
    /// channel for sending a note, name or quote to another worker.
    enum Footer {
        case absent, ambiguous, common(Int)
    }

    static func footer(in text: String, records: [NSRange]) -> Footer {
        guard let last = records.last else { return .absent }
        let value = text as NSString
        let tail = value.substring(from: last.location)
        let header = #"(?im)^(?:requirements? for both(?: (?:offers?|quotes?|options?))?|both (?:offers?|quotes?|options?) must meet|两(?:份|家|个方案|份报价)(?:都|均)?(?:按|依照)以下要求(?:核对|核算|检查|比较)|两(?:份|家|个方案|份报价)(?:的)?共同要求)[ \t]*[:：]"#
        guard let matcher = try? NSRegularExpression(pattern: header) else { return .ambiguous }
        let positions = matcher.matches(in: tail, range: NSRange(location: 0, length: tail.utf16.count))
        guard let position = positions.first else {
            if case .common(let offset) = compactFormat(in: text, records: records) { return .common(offset) }
            return tableBudget(in: text, records: records)
        }
        let offset = last.location + position.range.location
        guard positions.count == 1, records.count == 2, records[0].location > 0,
              !text.contains(String(repeating: "\u{60}", count: 3)) else { return .ambiguous }
        let instruction = value.substring(to: records[0].location)
        guard RecallPolicy.direct(instruction).contains(
            /\b(?:check|compare|review|verify|evaluate|assess|assistants?|agents?)\b|核[对算价]|两位助手|比较|对比|检查|评估/.ignoresCase())
        else { return .ambiguous }
        // No amount or quantity is promoted by looking at the last
        // sentence. A shared row is valid only in an unambiguous grid with
        // two separate, fully labelled offers. Even matching note rows can
        // introduce the following line, so their presence closes this path.
        var labels = Set<String>()
        for (row, stop) in zip(records, [last.location, offset]) {
            guard row.location > 0, [10, 13].contains(value.character(at: row.location - 1)) else { return .ambiguous }
            let part = value.substring(with: NSRange(location: row.location, length: stop - row.location))
                .trimmingCharacters(in: .newlines)
            let heading = value.substring(with: row).lowercased()
            guard labels.insert(heading).inserted, !part.contains(where: \.isNewline),
                  let field = part.firstIndex(where: { ":：".contains($0) }),
                  part[..<field].trimmingCharacters(in: .whitespaces).lowercased() == heading,
                  !part[part.index(after: field)...].contains(/[:：]/), part.contains(/[0-9]/),
                  !part.contains(/[,，][ \t]*$/),
                  !RecallPolicy.direct(part).contains(/[“「『‘”」』’"]/) else { return .ambiguous }
        }
        let fields = value.substring(from: offset + position.range.length)
            .trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: ".。")))
            .lowercased()
        guard fields.utf8.count <= 384, !fields.contains(where: \.isNewline) else { return .ambiguous }
        var roles = Set<Requirement>()
        for field in fields.split(omittingEmptySubsequences: false, whereSeparator: { "，,；;".contains($0) }) {
            let clause = field.trimmingCharacters(in: .whitespaces)
            guard let role = Requirement(clause), roles.insert(role).inserted else { return .ambiguous }
        }
        return roles.count >= 2 ? .common(offset) : .ambiguous
    }

    private enum Requirement {
        case quantity, price, delivery

        init?(_ clause: String) {
            if clause.wholeMatch(of:
                /(?:至少|不少于|最少|需要)\s*[0-9]{1,7}\s*(?:份|本|张|件|套|个)|(?:at least|minimum(?: of)?|no fewer than) [0-9]{1,7} (?:copies|posters|units|items|seats|sets)/) != nil {
                self = .quantity
            } else if clause.wholeMatch(of:
                /(?:总价|总额|预算|总预算|合计)?(?:含税运|含税和运费|含税含运费|含运费|含税)?(?:不超过|最多|至多|上限为?)\s*[¥￥$]?[0-9]{1,9}(?:\.[0-9]{1,2})?\s*(?:元|美元|欧元)?|(?:(?:all-in |total )?(?:cost |price )?)?(?:at most|no more than|up to|not over|under|cap(?: of)?|budget(?: of)?) (?:usd |eur |gbp |[$£€¥])?[0-9]{1,9}(?:\.[0-9]{1,2})?(?: all-in| (?:including|with) tax and (?:shipping|delivery))?/) != nil {
                self = .price
            } else if clause.wholeMatch(of:
                /(?:本|这|下)?(?:周|星期)[一二三四五六日天](?:之?前|当天)?(?:到|送达|交付|到达|到货)|(?:delivery |deliver |arrival |arrive |delivered |due )?(?:by|before|no later than) (?:monday|tuesday|wednesday|thursday|friday|saturday|sunday)/) != nil {
                self = .delivery
            } else { return nil }
        }
    }
}
