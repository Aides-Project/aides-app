import AidesCore
import Foundation

/// A literal row constraint for storage.list only. It cannot select a
/// connector, enable lookup, map business synonyms or grant another read.
struct RecordRestriction: Equatable, Sendable {
    private enum Kind: String { case title, identifier, order }
    private var kind = Kind.title
    #if DEBUG
    var probeKind: String { kind.rawValue }
    #endif
    private var value: String
    private var qualifier: [String: String] = [:]
    var singleID: Bool { kind == .identifier && resolved }
    var ordered: Bool { kind == .order && resolved }
    private(set) var exactRecordCommand = false
    private(set) var target: SourceLocation?

    init?(_ raw: String, direct: String, operations: [ComponentContextRead]) {
        var lists = operations.filter(ReadConditions.pagedList)
        guard !lists.isEmpty else { return nil }
        if operations.contains(where: \.explicit) { lists.removeAll { !$0.explicit } }
        // Only a complete instruction can pair an ID with an exclusion
        // of other records. An ID in an example cannot activate a read.
        // A request to list columns supplies no predicate. Ignore *only*
        // a complete output clause, never a second constraint in that clause.
        let identifier = /\b(?:record|entry|item|with|matching|(?:find|check|read|show)(?: only)?(?: the)?) id(?=\s|[:：=#])|\bid\s*[:：=#]|编号(?=\s*(?:为|是|[:：=#]|[A-Za-z0-9_-]))/.ignoresCase()
        let columns = /(?:include|return|show|list) (?:the )?(?:(?:record|entry|item) )?id(?: (?:and|with) (?:the )?title| for each(?: (?:record|entry|item))?|, (?:then )?(?:the )?title)?/.ignoresCase()
        // A request for the title *of* a specific alphanumeric key
        // cannot be satisfied by a title search or by the first page.
        if let key = direct.firstMatch(of: /\btitle of ([A-Za-z0-9_-]{2,120}) (?:in|from) ([\p{L}\p{N} _-]{1,120})[.!?]?$/.ignoresCase()),
           key.1.contains(where: \.isLetter), key.1.contains(where: \.isNumber) {
            kind = .identifier
            value = String(key.1)
            guard raw == direct, raw.utf8.count <= 2048,
                  direct[..<key.range.lowerBound].wholeMatch(of: /(?:please )?(?:read|show|give|find|check)(?: me)? (?:the )?/.ignoresCase()) != nil
            else { return }
            let source = key.2.trimmingCharacters(in: .whitespaces)
            let locations = lists.filter { op in
                if op.hasListName(source) { return true }
                guard let split = source.range(of: " in ", options: [.backwards, .caseInsensitive]),
                      op.localAreaName?.caseInsensitiveCompare(
                        String(source[split.upperBound...])) == .orderedSame else { return false }
                return op.hasListName(String(source[..<split.lowerBound]))
            }
            if locations.count == 1, let op = locations.first, op.effects == "read", !op.mutatingAction,
               op.descriptor["input"]?["properties"]?["ids"]?["type"] == .string("array") {
                target = op.location
                exactRecordCommand = true
            }
            return
        }
        if direct.contains(identifier), direct.split(whereSeparator: { ".。!！?？;\n".contains($0) }).contains(where: {
            $0.contains(identifier) && $0.trimmingCharacters(in: .whitespaces).wholeMatch(of: columns) == nil
        }) {
            kind = .identifier
            let body = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard raw.utf8.count <= 2048, raw == direct else { value = ""; return }
            let name: String
            if let zh = body.wholeMatch(of: /在\s*(?:[\p{L}\p{N} _-]{1,64}的\s*)?([\p{L}\p{N} _-]{1,80}?)\s*[里中]\s*[，,]?\s*[只仅]?(?:查[看询]?|读取?)(?:一下)?(?:记录)?编号\s*[为是:：]?\s*([a-zA-Z0-9_-]{1,120})(?:[，,]\s*(?:不要|别)读(?:别的|其他记录))?[。！]?/) {
                name = String(zh.1)
                value = String(zh.2)
            } else if let en = body.wholeMatch(of: /(?:please )?(?:check|read|show|find) (?:only )?(?:the )?(?:(?:record|entry|item) (?:with )?)?ID(?:\s*[:：=#]\s*|\s+)([a-zA-Z0-9_-]{1,120}) (?:in|from) ([\p{L}\p{N} _-]{1,80})[.!]?/.ignoresCase()) {
                value = String(en.1)
                name = String(en.2)
            } else if let named = body.wholeMatch(of: /(?:please )?(?:check|read|show|find) (?:only )?(?:the )?(?:entry|item|record) (?:in|from) ([\p{L}\p{N} _-]{1,80}?) with ID(?:\s*[:：=#]\s*|\s+)([a-zA-Z0-9_-]{1,120})[.!]?/.ignoresCase()) {
                name = String(named.1)
                value = String(named.2)
            } else if let named = body.wholeMatch(of: /请?[只仅]?(?:查[看询]?|读取?)\s*([\p{L}\p{N} _-]{1,80}?)\s*[里中]\s*编号\s*[为是:：=]\s*([a-zA-Z0-9_-]{1,120})\s*的(?:记录|条目)[。！]?/) {
                name = String(named.1)
                value = String(named.2)
            } else { value = ""; return }
            lists.removeAll { !$0.hasListName(name.trimmingCharacters(in: .whitespaces)) }
            if lists.count == 1, let op = lists.first, op.effects == "read", !op.mutatingAction,
               op.descriptor["input"]?["properties"]?["ids"]?["type"] == .string("array") {
                target = op.location
                exactRecordCommand = true
            }
            return
        }
        let header = /\b(?:(?:entry|item|record) (?:titled|called|named)|\p{L}+ (?:titled|called|named)(?=\s+[^.!?\n]+\s+(?:in|from)\s+)|\p{L}+ titled(?=\s+[^.!?\n]+\s+with\s+)|(?:with|matching) (?:the )?title|whose title is)\b\s*|\btitle\s*[:=]\s*|标题(?:为|是|[:：=])\s*/.ignoresCase()
        let order = /\bby (ascending|descending) ID\b/.ignoresCase()
        // Recognizing a requested order is separate from proving its
        // applicability. Do not drop a second predicate or a negated sort.
        let hasOrder = direct.contains(/\b(?:sort(?:ed)?\s+by|by\s+(?:id\b|(?:ascending|descending)\b))/.ignoresCase())
        if hasOrder {
            kind = .order
            guard direct == raw, direct.utf8.count <= 2048, !direct.contains(header),
                  let direction = direct.firstMatch(of: order),
                  !direct.contains(/\b(?:title|where|not|never|without)\b|n['’]t\b|标题|[不别勿]/.ignoresCase()),
                  direct.matches(of: order).count == 1,
                  ReadConditions.pageCounts(direct.lowercased()).count == 1,
                  lists.count == 1, let op = lists.first else { value = ""; return }
            // The sort modifier ends the account name. A selected list
            // must not complete a longer, unavailable name by prefix.
            let prefix = direct[..<direction.range.lowerBound]
            if let address = prefix.firstMatch(of: /\b(?:of|in|from) ([\p{L}\p{N} _-]{1,80})\s*$/.ignoresCase()),
               !op.hasListName(address.1.trimmingCharacters(in: .whitespaces)) {
                value = ""
                return
            }
            value = String(direction.1).lowercased()
            let props = op.descriptor["input"]?["properties"]
            if props?["sort"]?["type"] == .string("string"),
               props?["descending"]?["type"] == .string("boolean") {
                target = op.location
            }
            return
        }
        guard direct.contains(header) else { return nil }
        let markers = raw.matches(of: header)
        guard markers.count == 1, let marker = markers.first else { value = ""; return }
        var tail = raw[marker.range.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
        if let last = tail.last, ".。!?！？".contains(last) { tail.removeLast() }
        var lead = raw[..<marker.range.lowerBound]
        var field: (String, String)?
        if let clause = tail.firstMatch(of: /\s+with\s+(?:the\s+)?([\p{L}\p{N}_-]+)\s+([\p{L}_]+)(?=$|[?!.]|\s+(?:in|from)\s)/.ignoresCase()) {
            guard raw == direct, raw.utf8.count <= 2048 else { value = ""; return }
            field = (String(clause.2).lowercased(), String(clause.1))
            let rest = tail[clause.range.upperBound...]
            // A second sentence can name the list, but cannot be part
            // of a literal or supply an additional lookup.
            if let first = rest.first, "?!.".contains(first) {
                guard let address = rest.firstMatch(of: /\b(?:in|from)\s+([\p{L}\p{N} _-]+?)(?=\s+and\b|$)/.ignoresCase()),
                      !rest.contains(/\b(?:or|except|without|not|another|instead)\b/.ignoresCase()),
                      rest.matches(of: /\b(?:in|from)\s+/.ignoresCase()).count == 1 else { value = ""; return }
                lists.removeAll { !$0.hasListName(String(address.1)) }
                tail.removeSubrange(clause.range.lowerBound...)
            } else {
                tail.removeSubrange(clause.range)
            }
        }
        var addressed = false
        func names(_ op: ComponentContextRead, _ label: String) -> Bool {
            if op.hasListName(label) { return true }
            guard let name = op.descriptor["name"]?.text else { return false }
            return op.explicit && op.title == op.component + " · " + name &&
                op.title.caseInsensitiveCompare(label) == .orderedSame
        }
        if marker.output.hasPrefix("标题") {
            if let location = lead.firstMatch(of: /在\s*([^。，、；\n]{1,80}?)\s*[里中]\s*(?:查找|查[看阅询]?|读取?)\s*$/) {
                let label = location.1.trimmingCharacters(in: .whitespaces)
                lists = lists.filter { names($0, label) }
                addressed = location.range.lowerBound == raw.startIndex
                lead = raw[..<location.range.lowerBound]
            }
            if let end = tail.firstMatch(of: /\s*的(?:记录|条目)$/) { tail.removeSubrange(end.range) }
        } else {
            // A source can precede the predicate too. A failed address
            // must not transfer its literal to a different available list.
            if let match = lead.firstMatch(of: /\b(?:entry|record|item)s?\s+(?:in|from)\s+([^,.!?;\n]+)$/.ignoresCase()) {
                let label = match.1.trimmingCharacters(in: .whitespaces)
                lists.removeAll { !names($0, label) }
                addressed = true
                lead = raw[..<match.range.lowerBound]
            }
            // A missing source must not turn the remainder into part of
            // a title on whichever other list happened to be available.
            if let separator = tail.firstMatch(of: /\s+(?:in|from)\s+/.ignoresCase()) {
                let suffix = tail[separator.range.upperBound...].lowercased()
                addressed = !addressed && !suffix.contains(" in ")
                lists = lists.filter { op in
                    if names(op, suffix) { return true }
                    guard let place = suffix.range(of: " in ", options: .backwards) else { return false }
                    return op.hasListName(String(suffix[..<place.lowerBound]))
                }
                tail = String(tail[..<separator.range.lowerBound])
            }
        }
        let command = lead.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !command.contains(/[:：]/) else { value = ""; return }
        if let quote = tail.wholeMatch(of: /(?:“([^”]+)”|"([^"]+)"|「([^」]+)」)/) {
            tail = String(quote.1 ?? quote.2 ?? quote.3 ?? "")
        } else if tail.contains(/\b(?:and|or)\b|或者/.ignoresCase()) {
            value = ""
            return
        }
        guard tail.wholeMatch(of: /[\p{L}\p{N} _-]{1,120}/) != nil, lists.count == 1,
              let action = lists.first else { value = ""; return }
        if let (name, literal) = field {
            let keys = action.listStringFields.filter {
                $0.lowercased() == name || $0.lowercased() == name + "s"
            }
            guard keys.count == 1, let key = keys.first, key != "title", key != "id", key != "version",
                  action.listStringFields.contains("title"), literal.utf8.count <= 120
            else { value = ""; return }
            qualifier[key] = literal
        }
        value = tail
        target = action.location
        // A validated literal occupies just the title slot. A command
        // inside a quotation or another instruction cannot use this path.
        exactRecordCommand = addressed && action.effects == "read" && !action.mutatingAction &&
            (marker.output.hasPrefix("标题") ? command.isEmpty :
                command.wholeMatch(of: /(?:please )?(?:find|read|check|show|look up)(?: only)?(?: the)?(?: (?:entry|record|item))?/.ignoresCase()) != nil)
    }

    // A change of key has no authority of its own. Retain the exact
    // operation and binding version. Both IDs must be unquoted literals.
    func revisingID(_ text: String) -> Self? {
        guard singleID, text.utf8.count <= 512, text == RecallPolicy.direct(text) else { return nil }
        let clauses = text.split { ".。!！;；\n".contains($0) }
        guard let last = clauses.last?.trimmingCharacters(in: .whitespaces),
              let edit = last.wholeMatch(of: /(?:(?:please )?(?:use|go by|read|check)\s+|改(?:用|查)\s*)([a-zA-Z0-9_-]{2,120})(?: instead)?\s*(?:and (?:leave|exclude|omit)|[，,]\s*(?:排除|不要|别用))\s*([a-zA-Z0-9_-]{2,120})(?: out)?/.ignoresCase()),
              edit.1 != edit.2, edit.1.contains(where: \.isNumber), edit.1.contains(where: \.isLetter),
              edit.2 == value || edit.1 == value else { return nil }
        var result = self
        // A bare exclusion, qualifying clause or unrelated second command
        // can withdraw the old key but cannot establish the replacement.
        let introduction = clauses.dropLast()
        if introduction.count > 1 || introduction.contains(where: {
            !$0.contains(/\b(?:wrong|incorrect|mistake|typo)\b|有误|错/.ignoresCase()) ||
            $0.contains(/\b(?:if|unless|until|not|never|only|read|from|with|instead)\b|[不别若]|如果|[\d:?？：]/.ignoresCase())
        }) || (last.contains(/\bleave\b/.ignoresCase()) && !last.lowercased().hasSuffix(" out")) {
            result.value = ""
            return result
        }
        result.value = String(edit.1)
        return result
    }

    var resolved: Bool { !value.isEmpty && target != nil }

    func matches(_ input: CJ?) -> Bool {
        guard resolved, let args = input?.objectValue else { return false }
        // Extra predicates can manufacture an empty result even when
        // the requested item exists. Compare the complete selection.
        let selection = args.filter { !["limit", "offset", "fields", "revision"].contains($0.key) }
        if singleID { return selection == ["ids": .array([.string(value)])] }
        if ordered {
            return selection.keys.allSatisfy { $0 == "sort" || $0 == "descending" } &&
                selection["sort"] == .string("id") &&
                (selection["descending"] ?? .bool(false)) == .bool(value == "descending")
        }
        var fields = qualifier.mapValues(CJ.string)
        fields["title"] = .string(value)
        if selection == ["filter": .object(fields)] { return true }
        guard selection.count == 1, let tests = selection["where"]?.list,
              tests.count == fields.count else { return false }
        return fields.allSatisfy { field, literal in
            tests.contains(.object(["field": .string(field), "op": .string("eq"), "value": literal]))
        }
    }

    func proof(for key: String) throws -> String {
        if let keyValue = qualifier.first {
            return try TaskBasis.fingerprint([key, kind.rawValue, value, keyValue.key, keyValue.value])
        }
        return try TaskBasis.fingerprint(kind == .title ? [key, value] : [key, kind.rawValue, value])
    }
}
