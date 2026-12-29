import Foundation

extension SubagentMessage {
    /// Only whole, bounded constraints can be shared from the end of the last
    /// source. An imperative inside a document does not change its audience.
    static func isSharedConstraint(_ raw: String) -> Bool {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: ".!?。！？；;")))
            .lowercased()
        guard (1...300).contains(text.utf8.count) else { return false }
        if text.wholeMatch(of: /(?:shared|common|overall|combined|total|our) (?:all-in )?(?:budget|cap|limit)(?: is| of|:| =)? *(?:usd|eur|gbp|rmb|cny|[$€£¥])? *[0-9][0-9,.]*(?: *(?:usd|eur|gbp|rmb|cny|dollars|euros|yuan))?/) != nil ||
            text.wholeMatch(of: /(?:we|(?:our|the) (?:team|client|customer|buyer)) (?:needs?|requires?|must have) (?:at least |at most |no more than |a minimum of |a maximum of )?[0-9][0-9,.]*(?: [a-z]{1,20})?/) != nil ||
            text.wholeMatch(of: /(?:共同预算|总预算|总上限|共同上限|统一预算)(?:为|是|最多|不超过|[:：=])? *[¥￥$]? *[0-9][0-9,.]*(?: *[万千]?(?:美|欧)?元)?/) != nil ||
            text.wholeMatch(of: /(?:我们|我方|团队|客户)(?:需要|要求)?(?:至少|最多|不超过) *[0-9]+ *[份个件台张套人条]/) != nil ||
            text.wholeMatch(of: /(?:请)?(?:最多|只|仅)(?:输出|列出|显示|给出) *[0-9一二三四五六七八九十]+ *[行条项句字]/) != nil ||
            text.wholeMatch(of: /(?:请)?(?:不要|禁止|不得)(?:下单|写入|购买|修改|发送|执行|联系供应商)/) != nil {
            return true
        }
        // Output formatting can describe the requested comparison. Reject
        // free-form text, identifiers, addresses and amounts in that slot.
        guard text.contains(/^(?:compare|give|show|report|identify|return|which|summari[sz]e|do not)\s/) else { return false }
        let allowed: Set<Substring> = [
            "compare", "show", "give", "report", "identify", "return", "which", "summarize", "summarise",
            "do", "not", "buy", "anything", "write", "place", "order", "send", "contact", "vendors",
            "the", "a", "an", "and", "all", "in", "to", "for", "each", "both", "original", "their",
            "rates", "ratios", "arithmetic", "fractions", "percentages", "percent", "proportions", "sold",
            "rounded", "nearest", "whole", "decimal", "places", "branch", "performed", "better", "best",
            "offers", "quotes", "results", "prices", "costs", "totals", "after", "tax", "recommendation",
            "flag", "exception", "exceptions", "differences", "conflicts", "evidence", "calculations"
        ]
        return text.split(whereSeparator: { $0.isWhitespace || $0 == "," }).allSatisfy { allowed.contains($0) }
    }
}

extension SubagentMessage {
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
        guard let position = positions.first else { return .absent }
        let offset = last.location + position.range.location
        guard positions.count == 1, records.count == 2, records[0].location > 0,
              !text.contains(String(repeating: "\u{60}", count: 3)) else { return .ambiguous }
        let instruction = value.substring(to: records[0].location)
        guard RecallPolicy.direct(instruction).contains(
            /\b(?:check|compare|review|verify|evaluate|assess|assistants?|agents?)\b|核[对算价]|两位助手|比较|对比|检查|评估/.ignoresCase())
        else { return .ambiguous }
        var lineCount: Int?
        for (row, stop) in zip(records, [last.location, offset]) {
            guard row.location > 0, [10, 13].contains(value.character(at: row.location - 1)) else { return .ambiguous }
            let part = value.substring(with: NSRange(location: row.location, length: stop - row.location))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let lines = part.split(whereSeparator: \.isNewline)
            guard let offer = lines.first, offer.contains(/[0-9]/), offer.contains(/[:：]/),
                  lines.count <= 2, lineCount == nil || lineCount == lines.count,
                  !part.contains(/[:：,，]$/),
                  !RecallPolicy.direct(part).contains(/[“「『‘”」』’"]/) else { return .ambiguous }
            if lines.count == 2 {
                // A matched pair of note rows stays private, even when the
                // note asks to share it. An open quotation, directive or
                // orphan continuation cannot establish a shared boundary.
                let note = lines[1].trimmingCharacters(in: .whitespaces)
                guard note.contains(/^(?:(?:private |internal |vendor |supplier )?(?:note|notes|remark|remarks)|(?:内部|私有|私下|本方|商家|供应商|各自)?(?:备注|附言|附注|说明))\s*[:：]\s*\S/.ignoresCase())
                else { return .ambiguous }
            }
            lineCount = lines.count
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
