import AidesCore
import Foundation

/// A literal row constraint for storage.list only. It cannot select a
/// connector, enable lookup, map business synonyms or grant another read.
struct RecordRestriction: Equatable, Sendable {
    private enum Kind: String { case title, identifier, order }
    private var kind = Kind.title
    #if DEBUG
    var probeKind: String { kind.rawValue }
    var probeHasLiteral: Bool { !value.isEmpty }
    #endif
    private var value = ""
    private var qualifier: [String: String] = [:]
    var singleID: Bool { kind == .identifier && resolved }
    var ordered: Bool { kind == .order && resolved }
    private(set) var needsExactList = false
    private(set) var exactRecordCommand = false
    // Set only by a complete existence predicate. Its indefinite article
    // is part of the subject, never a requested page size.
    private(set) var existenceCheck = false
    private(set) var hasUnverifiedList = false
    private(set) var requestedColumn: String?
    private var columns = [SourceLocation: String]()

    func requestedColumn(for location: SourceLocation) -> String? {
        columns[location] ?? requestedColumn
    }
    private(set) var exactTitleRead = false

    // A completed scalar proves only its own column on its own list. A
    // paired request needs a separately bound projection for every source.
    // This must not make the whole request a single editable command.
    private var exactColumnPair = false

    // Finding a literal and its table does not prove which part can leave
    // the host. Keep the affirmative record action separate from the absence
    // of a recognized field. A partial parse cannot fall back to a full row.
    private var recordAction = false
    var boundCloudOutput: Bool {
        guard kind == .title else { return true }
        if existenceCheck { return true }
        if requestedColumn != nil || !columns.isEmpty {
            return exactTitleRead && !targets.isEmpty && targets.allSatisfy { requestedColumn(for:$0) != nil }
        }
        return recordAction
    }

    func titleField(for source: SourceLocation) -> String? {
        // This describes only the approved projection. A named subject can
        // bind one column without consuming every request in the question.
        guard kind == .title, resolved, exactTitleRead, !existenceCheck, !hasUnverifiedList,
              qualifier.isEmpty, targets.contains(source) else { return nil }
        return requestedColumn(for: source)
    }

    var singleTitleField: String? { target.flatMap { titleField(for: $0) } }
    func canVerifyTitleResult(for source: SourceLocation) -> Bool {
        existenceCheck ? targets.contains(source) : titleField(for: source) != nil
    }

    // A complete field question can finish discovery without becoming a
    // record command (in particular, it grants no authority to edit a key).
    var canFinishFromTitle: Bool {
        existenceCheck || exactColumnPair || ((exactRecordCommand || asksForField) && singleTitleField != nil)
    }

    // A subject can bind a single output column without proving that the
    // entire task is finished. Never turn this into an exactRecordCommand
    // or let an independent policy supply a missing operand.
    private var asksForField = false
    var acceptsReadPolicy: Bool {
        guard kind == .title, resolved, exactTitleRead, !hasUnverifiedList,
              let owner = target else { return false }
        if exactRecordCommand { return canFinishFromTitle }
        return asksForField && requestedColumn(for: owner) != nil
    }

    // The same literal may be requested independently in two named tables.
    // Never collapse that request to whichever single binding is available.
    private(set) var targets = Set<SourceLocation>()
    private(set) var target: SourceLocation? {
        get { targets.count == 1 ? targets.first : nil }
        set { targets = Set([newValue].compactMap { $0 }) }
    }

    init?(_ raw: String, direct: String, operations: [ComponentContextRead], cloudLists: Bool = false) {
        var lists = operations.filter(ReadConditions.pagedList)
        guard !lists.isEmpty else { return nil }
        if operations.contains(where: \.explicit) { lists.removeAll { !$0.explicit } }
        // Only a complete instruction can pair an ID with an exclusion
        // of other records. An ID in an example cannot activate a read.
        // A request to list columns supplies no predicate. Ignore *only*
        // a complete output clause, never a second constraint in that clause.
        let identifier = /\b(?:record|entry|item|with|matching|(?:find|check|read|show)(?: only)?(?: the)?) id(?=\s|[:：=#])|\bid\s*[:：=#]|编号(?=\s*(?:为|是|[:：=#]|[A-Za-z0-9_-]))/.ignoresCase()
        let columns = /(?:include|return|show|list) (?:the )?(?:(?:record|entry|item) )?id(?: (?:and|with) (?:the )?title| for each(?: (?:record|entry|item))?|, (?:then )?(?:the )?title)?/.ignoresCase()
        let header = /\b(?:(?:entry|item|record) (?:titled|called|named)|\p{L}+ (?:titled|called|named)(?=\s+[^.!?\n]+\s+(?:in|from)\s+)|\p{L}+ titled(?=\s+[^.!?\n]+\s+with\s+)|(?:with|matching) (?:the )?title|whose title is)\b\s*|\btitle\s*[:=]\s*|标题(?:正好|恰好)?(?:为|是|[:：=])\s*|[里中]\s*叫\s*/.ignoresCase()
        let specified = direct.contains(identifier) && direct.split(whereSeparator: { ".。!！?？;\n".contains($0) }).contains {
            $0.contains(identifier) && $0.trimmingCharacters(in: .whitespaces).wholeMatch(of: columns) == nil
        }
        if !specified, let lookup = Self.rowLookup(raw, direct: direct, lists: lists, cloudLists: cloudLists) {
            value = lookup.title
            targets = lookup.locations
            existenceCheck = lookup.existence && !targets.isEmpty
            hasUnverifiedList = existenceCheck && lookup.hasUnverifiedList
            exactRecordCommand = lookup.complete && targets.count == 1
            requestedColumn = lookup.column
            self.columns = lookup.columns
            recordAction = lookup.recordAction
            exactColumnPair = cloudLists && lookup.complete && lookup.scoped && !lookup.existence &&
                targets.count == 2 && Set(lookup.columns.keys) == targets
            exactTitleRead = lookup.scoped && !targets.isEmpty
            needsExactList = !value.isEmpty && targets.isEmpty
            return
        }
        // A quoted title in a description is still a predicate. Never let
        // an unresolved source, missing command, or extra condition fall
        // through to the general (unfiltered) list path.
        if !direct.contains(header), direct.contains(/(?:名为|叫(?:作|做)?)/),
           raw.contains(/(?:名为|叫(?:作|做)?)\s*[「“"『]/) || direct.contains(/[里中]\s*有[^。！？\n]{1,144}(?:名为|叫)/) {
            value = ""
            guard raw.utf8.count <= 2048, !specified,
                  let subject = Self.describedRecord(raw, lists: lists) else { return }
            value = subject.title
            target = subject.address
            needsExactList = subject.address == nil
            exactRecordCommand = !needsExactList
            recordAction = subject.column == nil
            if cloudLists, let field = subject.column {
                guard let key = lists.first(where: { $0.location == subject.address })?.projectionKey(field)
                else { target = nil; return }
                requestedColumn = key
                exactTitleRead = true
            }
            return
        }
        // A key in a record slot is a restriction even when the user omits
        // "ID". A projection, count or a digit in a list name isn't a key.
        let hasTitle = direct.contains(header)
        // A requested field belongs to a particular record, not to all
        // the lists that happen to expose that field. A missing binding
        // must not be confused with an unconstrained page.
        let subjectQuestion = direct.contains(/的\s*标题是(?:什么|哪)/)
        if (!hasTitle || subjectQuestion), !specified, let subject = Self.fieldSubject(raw, direct: direct, lists: lists) {
            value = subject.title
            target = subject.address
            needsExactList = !value.isEmpty && target == nil
            if cloudLists, let field = subject.column {
                guard let key = lists.first(where: { $0.location == subject.address })?.projectionKey(field)
                else {
                    #if DEBUG
                    ListReadProbe.check?("deny.unavailableField")
                    #endif
                    target = nil; return
                }
                requestedColumn = key
                exactTitleRead = true
                asksForField = subject.asksForField
            }
            // The subject-only path has no grammar for extra clauses.
            // An unaccounted condition cannot be dropped just because a
            // field, literal and address can all be recovered from a suffix.
            if cloudLists, direct.split(whereSeparator: { "。！？.!?;；，,\n".contains($0) })
                .filter({ !$0.trimmingCharacters(in:.whitespaces).isEmpty }).count != 1 {
                #if DEBUG
                ListReadProbe.check?("deny.unaccountedClause")
                #endif
                target = nil
                return
            }
            // The subject recognizer does not consume an arbitrary
            // preamble. Only a complete row directive can request detail.
            if cloudLists, subject.column == nil {
                recordAction = direct.wholeMatch(of: /\s*(?:please )?(?:read|show|check|find|look up)(?: me)? (?:the )?[a-z_-]+ (?:named|titled|called) [\p{L}\p{N}_-]+[.!]?\s*/.ignoresCase()) != nil
            }
            // Leave the usual eligibility, veto, method and list-name
            // checks in place. A subject is not itself a read command.
            return
        }
        let bare = !hasTitle && direct.contains(where: \.isNumber) &&
            direct.matches(of: /([a-z0-9_-]{2,120})(?:\s+(?:in|from)\s+|\s*的标题)/.ignoresCase()).contains { token in
                token.1.contains(where: \.isNumber) && token.1.contains(where: \.isLetter) &&
                    direct[..<token.range.lowerBound].suffix(80).contains(/\b(?:title of|find|read|show|check|look up)\b|[里中]/.ignoresCase())
            }
        let pair = !hasTitle && raw.utf8.count <= 2048 && direct.contains(where: \.isNumber)
            ? Self.keyAndAddress(direct) : nil
        if specified || bare || pair != nil {
            kind = .identifier
            let body = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard raw.utf8.count <= 2048, raw == direct else { value = ""; return }
            let name: String
            if let pair {
                name = pair.name
                value = pair.key
            } else if bare, !specified, let key = body.wholeMatch(of: /(?:what(?: is|['’]s) the title of |(?:please )?(?:read|show|give|find|check|look up)(?: me)? (?:(?:the )?title of )?)(?:\p{L}+ )?([A-Za-z0-9_-]{2,120}) (?:in|from) ([\p{L}\p{N} _'’-]{1,120}?)(?: and (?:tell|show) me its title)?[.!?]?/.ignoresCase()),
               key.1.contains(where: \.isLetter), key.1.contains(where: \.isNumber),
               !body.contains(/\b(?:not|never|if|or|without)\b/.ignoresCase()) {
                name = String(key.2)
                value = String(key.1)
            } else if bare, !specified, let key = body.wholeMatch(of: /请?(?:查[看询]?|读取?)(?:一下)?\s*([\p{L}\p{N} _-]{1,120}?)\s*[里中]\s*([a-zA-Z0-9_-]{2,120})\s*的标题[。？]?/) {
                name = String(key.1)
                value = String(key.2)
            } else if let zh = body.wholeMatch(of: /在\s*([\p{L}\p{N} _-]{1,120}?)\s*[里中]\s*[，,]?\s*[只仅]?(?:查[看询]?|读取?)(?:一下)?(?:记录)?编号\s*[为是:：]?\s*([a-zA-Z0-9_-]{1,120})(?:[，,]\s*(?:不要|别)读(?:别的|其他记录))?[。！]?/) {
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
            lists.removeAll { !Self.names($0, name) }
            if lists.count == 1, let op = lists.first, op.effects == "read", !op.mutatingAction,
               op.descriptor["input"]?["properties"]?["ids"]?["type"] == .string("array") {
                if cloudLists, body.contains(/\btitle of\b|\bits title[.?!]?$|标题吗?[。？?]?$/.ignoresCase()) {
                    guard op.projectionKey("title") == "title" else { value = ""; return }
                    requestedColumn = "title"
                }
                target = op.location
                exactRecordCommand = true
            }
            return
        }
        let order = /\bby (ascending|descending) ID\b/.ignoresCase()
        // Recognizing a requested order is separate from proving its
        // applicability. Do not drop a second predicate or a negated sort.
        let hasOrder = direct.contains(/\b(?:sort(?:ed)?\s+by|by\s+(?:id\b|(?:ascending|descending)\b))/.ignoresCase())
        if hasOrder {
            kind = .order
            guard direct == raw, direct.utf8.count <= 2048, !hasTitle,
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
        // A subject may precede its table. Bind only the named local
        // collection, never the first list with a title column.
        if raw == direct, raw.utf8.count <= 512,
           let subject = Self.namedSubject(direct, lists: &lists) {
            value = subject
            guard !subject.isEmpty, lists.count == 1, let op = lists.first, op.effects == "read", !op.mutatingAction,
                  op.listStringFields.contains("title"), !op.listStringFields.contains("name"),
                  let inputs = op.descriptor["input"]?["properties"],
                  inputs["filter"]?["type"] == .string("object") || inputs["where"]?["type"] == .string("array")
            else { return }
            target = op.location
            exactRecordCommand = true
            if cloudLists, direct.contains(/\bits title[.!]?$/) {
                guard op.projectionKey("title") == "title" else { value = ""; return }
                exactTitleRead = true
                requestedColumn = "title"
            } else { recordAction = true }
            return
        }
        guard hasTitle else {
            guard Self.unboundPredicate(direct, in: operations) else { return nil }
            value = ""
            return
        }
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
                lists.removeAll { !Self.names($0, String(address.1)) }
                tail.removeSubrange(clause.range.lowerBound...)
            } else {
                tail.removeSubrange(clause.range)
            }
        }
        var displayField: String?
        var nounOrOutput: String?
        var addressed = false
        let chinese = marker.output.hasPrefix("标题") || marker.output.contains("叫")
        if chinese {
            // A display instruction is neither a second predicate nor
            // part of the title. Require the *entire* suffix to be a
            // projection of a field on this same installed collection.
            if let output = tail.firstMatch(of: /[，,。]\s*请?(?:告诉我|给我|列出|显示)(?:它的|该条的|当前)?(\p{L}{1,24})$/) {
                let field = String(output.1)
                // A field can never disambiguate two owners.
                displayField = field
                tail.removeSubrange(output.range)
            }
            // A delimited literal can precede a noun. Keep only the quoted
            // value; a second condition cannot be appended to the slot.
            if let end = tail.firstMatch(of: /\s*的(?:记录|条目)$/) {
                tail.removeSubrange(end.range)
            } else if let title = tail.wholeMatch(of: /([「“"][^」”"]+[」”"])\s*的(\p{L}{1,24})/) {
                guard cloudLists || title.2.count <= 3 else { value = ""; return }
                tail = String(title.1)
                if cloudLists { nounOrOutput = String(title.2) }
            }
            let address = marker.output.contains("叫") ? raw[...marker.range.lowerBound] : lead
            if let location = address.wholeMatch(of: /请?(?:[只仅]|单独)?(从|在|查找|找(?:一下)?|查(?:一下)?)\s*([^。，、；\n]{1,120}?)\s*[里中]\s*((?:[只仅]|单独)?(?:查找|查[看阅询]?|读取?|调出)(?:一下)?)?\s*/),
               (location.1 == "从" || location.1 == "在") == (location.3 != nil) {
                let label = String(location.2)
                lists.removeAll { !Self.names($0, label) }
                addressed = true
                lead = lead.prefix(0)
            } else if !address.trimmingCharacters(in: .whitespaces).isEmpty {
                value = ""
                return
            }
        } else {
            // A source can precede the predicate too. A failed address
            // must not transfer its literal to a different available list.
            if let source = lead.wholeMatch(of: /(?:please )?(?:check|open|read) ([\p{L}\p{N} _-]{1,120})[.!]\s+((?:please )?(?:show|give) me (?:only )?(?:the )?)/.ignoresCase()) {
                lists.removeAll { !Self.names($0,String(source.1)) }
                addressed = true
                lead = source.2
            } else if let prefix = lead.prefixMatch(of: /(?:in|from)\s+([^,;.!?\n]{1,120}),\s*/.ignoresCase()) {
                let command = lead[prefix.range.upperBound...]
                guard command.wholeMatch(of: /(?:please )?(?:find|read|check|show|look up)(?: only)?(?: the)?\s*/.ignoresCase()) != nil
                else { value = ""; return }
                if tail.contains(/\s+(?:in|from)\s+/.ignoresCase()) {
                    // Match a leading area on the very same operation as
                    // the trailing list. Never silently drop a second list.
                    let place = String(prefix.1).trimmingCharacters(in: .whitespaces)
                    guard !operations.contains(where: { Self.names($0, place) }) else { value = ""; return }
                    if prefix.0.prefixMatch(of: /in\s+/.ignoresCase()) != nil,
                       lists.contains(where: { $0.localAreaName?.caseInsensitiveCompare(place) == .orderedSame }) {
                        lists.removeAll { $0.localAreaName?.caseInsensitiveCompare(place) != .orderedSame }
                        lead = command
                    } else {
                        // Keep ordinary setting phrases under the general
                        // scope checks, not the exact record shortcut.
                        guard let setting = prefix.0.wholeMatch(of: /[Ii]n the ([a-z]+),\s*/),
                              !operations.contains(where: {
                                  Self.names($0, String(setting.1)) ||
                                  $0.localAreaName?.caseInsensitiveCompare(String(setting.1)) == .orderedSame
                              }) else { value = ""; return }
                    }
                } else {
                    lists.removeAll { !Self.names($0, String(prefix.1)) }
                    addressed = true
                    lead = command
                }
            } else if let match = lead.firstMatch(of: /\b(?:entry|record|item)s?\s+(?:in|from)\s+([^,.!?;\n]+)$/.ignoresCase()) {
                let label = match.1.trimmingCharacters(in: .whitespaces)
                lists.removeAll { !Self.names($0, label) }
                addressed = true
                lead = raw[..<match.range.lowerBound]
            }
            // A missing source must not turn the remainder into part of
            // a title on whichever other list happened to be available.
            if let separator = tail.firstMatch(of: /\s+(?:in|from)\s+/.ignoresCase()) {
                let suffix = tail[separator.range.upperBound...].lowercased()
                addressed = !addressed && !suffix.contains(" in ")
                lists.removeAll { !Self.names($0, suffix) }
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
              let action = lists.first, action.effects == "read", !action.mutatingAction,
              action.listStringFields.isEmpty || action.listStringFields.contains("title") else { value = ""; return }
        if let nounOrOutput, nounOrOutput != action.localListNoun {
            guard displayField == nil else { value = ""; return }
            displayField = nounOrOutput
        }
        if let displayField {
            guard action.localListFields.contains(displayField) else { value = ""; return }
            if cloudLists {
                guard let key = action.projectionKey(displayField) else { value = ""; return }
                requestedColumn = key
                exactTitleRead = true
            }
        }
        if let (name, literal) = field {
            let keys = action.listStringFields.filter {
                $0.lowercased() == name || $0.lowercased() == name + "s"
            }
            guard keys.count == 1, let key = keys.first, key != "title", key != "id", key != "version",
                  action.listStringFields.contains("title"), literal.utf8.count <= 120
            else { value = ""; return }
            qualifier[key] = literal
        }
        // A table name and the kind of the named record are two distinct
        // constraints. Even the fallback must prove both on the same offer.
        if cloudLists, let typed = marker.output.wholeMatch(of: /([\p{L}_-]+)\s+(?:named|called|titled)\s*/.ignoresCase()) {
            let noun = typed.1.lowercased()
            guard ["entry", "record", "item"].contains(noun) || Self.collection(action, matches:noun)
            else {
                #if DEBUG
                ListReadProbe.check?("deny.nounConflict")
                #endif
                return
            }
        }
        let directive = command.wholeMatch(of: /(?:please )?(?:find|read|check|show|look up|show me|give me)(?: only)?(?: the)?(?: (?:entry|record|item))?/.ignoresCase()) != nil
        // The fallback scanner recognizes a title wherever it occurs. It is
        // not proof that a statement about a named entry requests a read.
        // Fully parsed questions and edits have already returned above.
        if cloudLists, !chinese, marker.output.contains(/\b(?:named|called|titled)\b/.ignoresCase()),
           !directive {
            guard command.wholeMatch(of: /(?:(?:can|could|would) you (?:please )?|please )?(?:find|read|check|show|look up|show me|give me)(?: only)?(?: (?:a|an|the))?/.ignoresCase()) != nil
            else {
                #if DEBUG
                ListReadProbe.check?("deny.unprovenAction")
                #endif
                return
            }
        }
        value = tail
        target = action.location
        exactRecordCommand = addressed && (chinese ? command.isEmpty : directive)
        recordAction = chinese ? addressed && command.isEmpty : directive
    }

    private static func collection(_ op: ComponentContextRead, matches noun: String) -> Bool {
        guard let table = op.descriptor["execution"]?["collection"]?.text.lowercased() else { return false }
        return table == noun || table == noun + "s"
    }

    /// Resolve a description and its independent, singular read command.
    /// The literal may occupy only the title slot. Neither the localized
    /// noun nor a field name can identify a list or supply a missing grant.
    private static func describedRecord(_ raw: String, lists: [ComponentContextRead])
        -> (address: SourceLocation?, title: String, column: String?)? {
        let slots = RecallPolicy.direct(raw, quoteMarker: "\u{fffc}")
        guard !raw.contains("\u{fffc}"), slots.filter({ $0 == "\u{fffc}" }).count == 1,
              let quoted = raw.firstMatch(of: /「([^」]+)」|“([^”]+)”|"([^"]+)"|『([^』]+)』/),
              let literal = quoted.1 ?? quoted.2 ?? quoted.3 ?? quoted.4,
              literal.wholeMatch(of: /[\p{L}\p{N} _-]{1,120}/) != nil,
              !literal.trimmingCharacters(in: .whitespaces).isEmpty,
              let halves = slots.wholeMatch(of: /\s*([^。，,！!？?；;\n]{1,160}?)\s*(?:名为|叫(?:作|做)?)\s*\u{fffc}\s*[。，,]\s*([^。！？\n]{1,120})[。！]?\s*/) else { return nil }
        let subject = String(halves.1)
        let parts = halves.2.split(omittingEmptySubsequences:false, whereSeparator:{ "，,".contains($0) })
        guard (1...2).contains(parts.count),
              parts[0].wholeMatch(of: /请?[只仅]?(?:打开|查[看阅询]?|读取?)这(?:一)?(?:篇|条|项|个|份)(?:记录|条目)?/) != nil else { return nil }
        let matches = lists.filter { op in
            guard let area = op.localAreaName, !area.isEmpty,
                  let owner = subject.range(of: area, options:[.anchored,.caseInsensitive]),
                  let locative = subject[owner.upperBound...].prefixMatch(of: /\s*[里中]\s*有(?:一)?(?:篇|条|项|个|份)?\s*/),
                  op.effects == "read", !op.mutatingAction, op.listStringFields.contains("title"),
                  op.descriptor["input"]?["properties"]?["filter"]?["type"] == .string("object")
            else { return false }
            let object = subject[locative.range.upperBound...].trimmingCharacters(in:.whitespaces)
            if op.hasListName(object) { return true }
            guard let noun = op.localListNoun, !noun.isEmpty, object.hasSuffix(noun) else { return false }
            return op.hasListName(object.dropLast(noun.count).trimmingCharacters(in:.whitespaces))
        }
        // Do not turn a missing table into a no-match result on some
        // other binding. Only a well-formed command needs a source prompt.
        let op = matches.count == 1 ? matches.first : nil
        var column: String?
        if parts.count == 2 {
            guard let field = parts[1].wholeMatch(of: /\s*把(?:它的)?(\p{L}{1,24}?)(?:原样)?(?:抄|列|写|显示)给我\s*/),
                  op?.localListFields.contains(String(field.1)) != false else { return nil }
            column = String(field.1)
        }
        return (op?.location, String(literal), column)
    }

    // Parse the owner(s), projection and row as separate slots. The only
    // evidence of a field/table is the installed schema of a granted list.
    // Unbound slots deny a page, they never fall through to a generic read.
    private struct RowLookup {
        var title = ""
        var locations = Set<SourceLocation>()
        var existence = false
        var hasUnverifiedList = false
        var complete = false
        var column: String?
        var scoped = false
        var recordAction = false
        var columns = [SourceLocation: String]()
    }

    private static func rowLookup(_ raw: String, direct: String, lists: [ComponentContextRead], cloudLists: Bool) -> RowLookup? {
        let marked = direct == raw ? raw : RecallPolicy.direct(raw, quoteMarker: "\u{fffc}")
        let chinese = /[里中]\s*(?:都)?查(?:一下)?\s+[\p{L}\p{N}_-]+|[里中]\s*有没有(?:一条)?(?:正好)?叫/
        let field = /\b([\p{L}_-]+)\s+of\s+(?:my|the)\s+(\p{Lu}[\p{L}\p{N}_-]{0,119}|\u{fffc})\s+([a-z][a-z_-]{0,63})\b/
        let names: [String]
        let title: String
        var existence = false
        let owners: (ComponentContextRead, String) -> Bool
        var complete = false
        var displayField: String?
        let read: TitleReadIntent?
        let explicitCloud = cloudLists && lists.allSatisfy(\.explicit)
        let project = explicitCloud ? TitleReadIntent.projected(raw) : nil
        let scalar = explicitCloud && project == nil ? TitleReadIntent.scalar(raw, lists: lists) : nil
        switch project.map(TitleReadIntent.Resolution.bound) ?? scalar ?? TitleReadIntent.parse(raw) {
        case .notApplicable: read = cloudLists && lists.allSatisfy(\.explicit) ? TitleReadIntent.compact(raw) : nil
        case .conflict:
            #if DEBUG
            ListReadProbe.check?("deny.titleIntentConflict")
            #endif
            return RowLookup()
        case .bound(let command): read = command
        }
        if let read {
            complete = true
            title = read.title
            existence = read.presence
            switch read.source {
            case .selected(let labels):
                names = labels
                owners = { op, name in op.explicit && (op.localListNoun == name || Self.names(op, name)) }
            case .localizedPair(let left, let right):
                names = [left, right]
                owners = { op, name in op.localListNoun == name }
            case .localized(let noun):
                names = [noun]
                owners = { op, name in op.localListNoun == name }
            case .named(let labels, let kind):
                names = labels
                owners = { op, name in
                    guard Self.names(op, name) else { return false }
                    guard let kind else { return true }
                    return Self.collection(op, matches: kind)
                }
            case .collection(let noun):
                names = [noun]
                owners = { Self.collection($0, matches: $1) }
            }
        // A single replacement can inherit the *table*, never the old
        // title. Both clauses must be self-contained, with a known output
        // field and no condition, second action, quote or incoming record.
        } else if raw == direct, raw.utf8.count <= 1024,
           let edit = marked.wholeMatch(of: /\s*(?:原[来本先]?|之前|先前)(?:想|准备|打算)(?:看|读|查阅?)\s+([\p{L}\p{N}_-]{1,120})\s+那(?:篇|条|项|份|张)(\p{Han}{1,32})\s*[，,。]\s*(?:请)?改(?:成|为)?(?:查[看询]?|看|读[取]?)\s+([\p{L}\p{N}_-]{1,120})\s+的(\p{Han}{1,24}?)(?:吧)?[。！？]?\s*/) {
            guard edit.1 != edit.3 else { return RowLookup() }
            let noun = String(edit.2)
            let tables = lists.filter { $0.localListNoun == noun }
            // A column must not break a tie between two identically
            // addressed tables. First resolve the owner, then the field.
            guard tables.count == 1, let source = tables.first,
                  source.localListFields.contains(String(edit.4)) else { return RowLookup() }
            names = [noun]
            title = String(edit.3)
            if cloudLists { displayField = String(edit.4) }
            complete = true
            owners = { op, name in op.localListNoun == name }
        } else if marked.contains(chinese) {
            guard raw == direct, raw.utf8.count <= 2048,
                  let match = marked.wholeMatch(of: /\s*(?:请|帮我)?(?:查一下[，,])?[只仅]?在?\s*([\p{L}]{1,48})[里中]\s*(?:都?查(?:一下)?\s+|(有没有)(?:一条)?(?:正好)?叫\s*)([A-Za-z][A-Za-z0-9_-]{0,119})\s*的?(?:[，,]\s*(?:分别)?告诉我有没有)?[。？?]?\s*/)
            else { return RowLookup() }
            names = match.1.components(separatedBy: "和")
            // A shared yes/no output still needs an independent proof per list.
            existence = match.2 != nil || marked.contains(/告诉我有没有[。？?]?\s*$/)
            title = String(match.3)
            owners = { op, name in op.localListNoun == name }
        } else if let item = marked.firstMatch(of: field) {
            guard raw.utf8.count <= 2048, marked.matches(of: field).count == 1,
                  marked[..<item.range.lowerBound].wholeMatch(of: /(?:(?:what(?: is|['’]s)|(?:(?:could|can) you |please )?(?:check|show|read)(?: me)?)\s+)(?:the )?(?:current )?/.ignoresCase()) != nil,
                  marked[item.range.upperBound...].wholeMatch(of: /[.?!]?\s*/) != nil,
                  let literal = literalName(String(item.2), raw:raw, marked:marked)
            else { return RowLookup() }
            let attribute = item.1.lowercased()
            if cloudLists { displayField = attribute }
            names = [String(item.3)]
            title = literal
            owners = { op, noun in
                guard let collection = op.descriptor["execution"]?["collection"]?.text.lowercased(),
                      collection == noun || collection == noun + "s" else { return false }
                return op.listStringFields.contains(attribute) || op.listFieldNames.contains(attribute)
            }
        } else { return nil }

        #if DEBUG
        ListReadProbe.check?("titleOwners")
        #endif
        var lookup = RowLookup(title: title, existence: existence, complete: complete, column: read?.column ?? displayField, scoped: read != nil || displayField != nil)
        if cloudLists, read?.bodyRequested == true {
            guard !lookup.existence, lookup.column == nil else { return RowLookup() }
            lookup.column = "body"
        }
        lookup.recordAction = read?.recordAction == true
        guard (1...2).contains(names.count), !names.contains("") else { return lookup }
        for (index, name) in names.enumerated() {
            let eligible = lists.filter { owners($0, name) }
            if eligible.isEmpty, read?.allowAuthorizedSubset == true, existence, names.count == 2 {
                // A missing grant is not a negative result. An ambiguous
                // binding, invalid schema or alias collision still fails
                // the whole request below. Never infer an alternate source.
                lookup.hasUnverifiedList = true
                continue
            }
            guard eligible.count == 1, let op = eligible.first,
                  op.effects == "read", !op.mutatingAction, op.listStringFields.contains("title"),
                  lookup.column.map({ op.projectionKey($0) != nil }) != false,
                  !op.listStringFields.contains("name"),
                  let fields = op.descriptor["input"]?["properties"],
                  fields["filter"]?["type"] == .string("object") || fields["where"]?["type"] == .string("array"),
                  lookup.locations.insert(op.location).inserted
            else {
                #if DEBUG
                if eligible.isEmpty { ListReadProbe.check?("deny.noMatchingOwner") }
                else if eligible.count > 1 { ListReadProbe.check?("deny.ambiguousOwner") }
                else { ListReadProbe.check?("deny.schemaOrBinding") }
                #endif
                return RowLookup(title: title)
            }
            if let area = read?.area, op.localAreaName?.caseInsensitiveCompare(area) != .orderedSame {
                #if DEBUG
                ListReadProbe.check?("deny.areaConflict")
                #endif
                return RowLookup(title: title)
            }
            if let excluded = read?.excludedName, op.localListNoun == excluded || Self.names(op, excluded) {
                #if DEBUG
                ListReadProbe.check?("deny.excludedOwner")
                #endif
                return RowLookup(title: title)
            }
            if let read, !read.projections.isEmpty {
                guard read.projections.count == names.count, op.explicit else { return RowLookup(title: title) }
                let outputIndex: Int
                if read.projectionOwners.isEmpty {
                    outputIndex = index
                } else {
                    // A field clause cannot substitute a different table or
                    // resolve an ambiguous alias by its column inventory.
                    let labels = read.projectionOwners
                    let matches = labels.indices.filter { owners(op, labels[$0]) }
                    guard labels.count == names.count, matches.count == 1, let match = matches.first,
                          lists.filter({ owners($0, labels[match]) }).count == 1 else { return RowLookup(title: title) }
                    outputIndex = match
                }
                let output = read.projections[outputIndex]
                if let kind = output.kind {
                    guard let collection = op.descriptor["execution"]?["collection"]?.text.lowercased(),
                          collection == kind || collection == kind + "s" else { return RowLookup(title: title) }
                }
                guard op.listFieldNames.contains(output.field) else { return RowLookup(title: title) }
                lookup.columns[op.location] = output.field
            }
            if let label = lookup.column { lookup.column = op.projectionKey(label) }
            if let domain = read?.choices {
                let keys = op.listFieldChoices.filter { domain.isSubset(of: $0.value) }.keys
                guard names.count == 1, lookup.column == nil, !domain.isEmpty,
                      keys.count == 1, let key = keys.first, domain.count == 2 || key == "status",
                      op.projectionKey(key) == key else { return RowLookup(title: title) }
                lookup.column = key
            }
        }
        return lookup
    }

    private static func fieldSubject(_ raw: String, direct: String, lists: [ComponentContextRead])
        -> (address: SourceLocation?, title: String, column: String?, asksForField: Bool)? {
        let uncertain: (SourceLocation?, String, String?, Bool) = (nil, "", nil, false)
        var column: String?
        var asksForField = false
        let named = /\b([\p{L}_-]+)\s+(?:named|called|titled)\b/.ignoresCase()
        let marked = direct == raw ? direct : RecallPolicy.direct(raw, quoteMarker: "\u{fffc}")
        let literal: String
        let eligible: [ComponentContextRead]
        if let item = direct.firstMatch(of: named) {
            guard raw.utf8.count <= 2048, direct.matches(of: named).count == 1,
                  !direct.contains(/\b(?:not|never|without|unless|if|except|or)\b|n['’]t\b/.ignoresCase()) else { return uncertain }
            let noun = item.1.lowercased()
            let prefix = direct[..<item.range.lowerBound]
            let suffix = marked.dropFirst(prefix.count)
            guard marked.hasPrefix(prefix), !prefix.contains(/\b(?:in|from|with|where)\b/.ignoresCase()),
                  let slot = suffix.wholeMatch(of: /[\p{L}_-]+\s+(?:named|called|titled)\s+([\p{L}\p{N}_-]{1,120}|\u{fffc})(?:\s+for me)?[.!?]?\s*/.ignoresCase()),
                  let title = literalName(String(slot.1), raw: raw, marked: marked)
            else { return uncertain }
            literal = title
            if let attribute = prefix.firstMatch(of: /\b([a-z_]+) (?:of|on) (?:the |my |a |an )?$/.ignoresCase()) {
                column = attribute.1.lowercased()
                // The noun, title and field have already been consumed by
                // this parse. Check only what introduces the field.
                let action = prefix[..<attribute.range.lowerBound].trimmingCharacters(in: .whitespaces)
                asksForField = action.wholeMatch(of:
                    /(?:what(?: is|['’]s)|(?:(?:please |(?:can|could|would) you )?(?:show|give|tell|read|check|look up)(?: me)?(?: only)?))(?: (?:the|my))?(?: current)?/.ignoresCase()) != nil
            }
            eligible = lists.filter { op in
                guard let table = op.descriptor["execution"]?["collection"]?.text.lowercased() else { return false }
                return table == noun || table == noun + "s"
            }
        } else {
            // The table and title identify a row. A requested output field
            // can narrow the valid owners, but omitting it must not unbind
            // that row. A dangling table/name pair is never a general page.
            let located = marked.contains(/表[里中]\s*的?\s*\u{fffc}/)
            let zh = /(\u{fffc}|\s+[\p{L}\p{N}_-]{1,120})\s*(?:(的)\s*(?=\p{script=Han})|(?=[。！？.!?]?\s*$))/
            guard marked.contains(zh) else { return located ? uncertain : nil }
            guard raw.utf8.count <= 2048 else {
                return located || marked.contains(/的\s*\p{script=Han}/) ? uncertain : nil
            }
            let slots = marked.matches(of: zh).filter { slot in
                let prefix = marked[..<slot.range.lowerBound].trimmingCharacters(in: .whitespaces)
                if slot.1 == "\u{fffc}" {
                    return slot.2 != nil || located || lists.contains {
                        $0.localListNoun.map { !$0.isEmpty && prefix.hasSuffix($0) } == true
                    }
                }
                guard slot.2 != nil else { return false }
                let field = marked[slot.range.upperBound...]
                return lists.contains { op in
                    op.localListNoun.map { !$0.isEmpty && prefix.hasSuffix($0) } == true ||
                        op.localListFields.contains(where: { field.hasPrefix($0) })
                }
            }
            guard let slot = slots.first else { return located ? uncertain : nil }
            var prefix = marked[..<slot.range.lowerBound].trimmingCharacters(in: .whitespaces)
            if let locator = prefix.firstMatch(of: /表[里中]的?$/) { prefix.removeSubrange(locator.range) }
            let field = marked[slot.range.upperBound...]
            let owners = lists.filter { op in
                guard let noun = op.localListNoun, !noun.isEmpty else { return false }
                return prefix.hasSuffix(noun)
            }
            let token = slot.1.trimmingCharacters(in: .whitespaces)
            guard located || !owners.isEmpty || lists.contains(where: {
                $0.localListFields.contains(where: { field.hasPrefix($0) })
            }) else { return nil }
            guard slots.count == 1, !direct.contains(/如果|假如|[若别勿不]|或者|除了|除外/),
                  let title = literalName(token, raw: raw, marked: marked) else { return uncertain }
            literal = title
            eligible = owners
            if slot.2 != nil {
                guard owners.count == 1, let owner = owners.first else {
                    #if DEBUG
                    ListReadProbe.check?("deny.subjectOwner")
                    #endif
                    return uncertain
                }
                let fields = owner.localListFields.filter { field.hasPrefix($0) }
                guard fields.count == 1 else {
                    #if DEBUG
                    ListReadProbe.check?("deny.subjectField")
                    #endif
                    return uncertain
                }
                column = fields.first
                if let noun = owner.localListNoun, let key = column {
                    let action = prefix.dropLast(noun.count).trimmingCharacters(in: .whitespaces)
                    let rest = field.dropFirst(key.count).trimmingCharacters(in: .whitespaces)
                    let question = rest.wholeMatch(of: /(?:是什么|是多少|如何)[。！？.!?]?/) != nil
                    let request = action.wholeMatch(of: /(?:请|麻烦|帮我)?(?:确认|核对|查|读|看|告诉我|我想知道)(?:一下)?/) != nil
                    asksForField = (action.isEmpty && question) ||
                        (request && (question || rest.wholeMatch(of: /[。！？.!?]?/) != nil))
                }
            }
        }
        guard eligible.count == 1, let op = eligible.first, op.effects == "read", !op.mutatingAction,
              op.listStringFields.contains("title"), !op.listStringFields.contains("name"),
              let inputs = op.descriptor["input"]?["properties"],
              inputs["filter"]?["type"] == .string("object") || inputs["where"]?["type"] == .string("array")
        else {
            #if DEBUG
            ListReadProbe.check?("deny.subjectEligibility")
            #endif
            return (nil, literal, nil, false)
        }
        return (op.location, literal, column, asksForField)
    }

    private static func literalName(_ value: String, raw: String, marked: String) -> String? {
        if raw == marked { return value == "\u{fffc}" ? nil : value }
        guard value == "\u{fffc}", !raw.contains("\u{fffc}"),
              marked.filter({ $0 == "\u{fffc}" }).count == 1,
              let span = raw.range(of: RecallPolicy.quotePattern, options: .regularExpression),
              let first = raw[span].first, "「“\"『《‘'".contains(first) else { return nil }
        let text = String(raw[span].dropFirst().dropLast())
        return text.wholeMatch(of: /[\p{L}\p{N}_-][\p{L}\p{N} _-]{0,119}/) == nil ? nil : text
    }

    private static func namedSubject(_ text: String, lists: inout [ComponentContextRead]) -> String? {
        if let item = text.wholeMatch(of: /[Ff]ind the ([\p{Lu}][\p{L}\p{N}_-]{0,119}) ([a-z]+) (?:in|from) (.{1,120}?) and (?:tell|show)(?: me)? its title[.!]?/) {
            lists.removeAll { !names($0, String(item.3)) }
            let noun = String(item.2)
            guard !item.1.contains(where: \.isNumber), let op = lists.first,
                  let table = op.descriptor["execution"]?["collection"]?.text,
                  table == noun || table == noun + "s" else { return "" }
            return String(item.1)
        }
        if let item = text.wholeMatch(of: /([^，。]{1,64}?)\s*[里中]\s*叫\s*([\p{L}\p{N}_-]{1,120})\s*的\s*([^，。]{1,120}?)\s*(?:记录|条目)[，,]\s*请?(?:查[找看阅询]?|读取?)(?:一下)?[。！]?/) {
            let area = item.1.trimmingCharacters(in: .whitespaces)
            lists.removeAll { $0.localAreaName?.caseInsensitiveCompare(area) != .orderedSame || !names($0, String(item.3)) }
            return String(item.2)
        }
        return nil
    }

    // A key and its source can occupy separate clauses. Neither clause
    // alone authorizes anything; the pair still uses the same address,
    // grant, schema and exact ids checks as a single-clause request.
    private static func keyAndAddress(_ text: String) -> (name: String, key: String)? {
        let clauses = text.split(omittingEmptySubsequences: false, whereSeparator: { ",，;；".contains($0) })
        guard clauses.count == 2 else { return nil }
        let left = clauses[0].trimmingCharacters(in: .whitespaces)
        let right = clauses[1].trimmingCharacters(in: .whitespaces)
        if let source = left.wholeMatch(of: /(?:in|from)\s+(.{1,120})/.ignoresCase()),
           let key = right.wholeMatch(of: /(?:please )?(?:find|read|show|check|look up) ([a-z0-9_-]{2,120})(?: and (?:tell|show)(?: me)? its title)?[.?]?/.ignoresCase()),
           key.1.contains(where: \.isLetter), key.1.contains(where: \.isNumber) {
            return (String(source.1), String(key.1))
        }
        if let key = left.wholeMatch(of: /(?:我只?(?:知道|记得))?编号\s*[为是:：=]?\s*([a-zA-Z0-9_-]{1,120})/),
           let source = right.wholeMatch(of: /(?:请|能|可以)?[从在]\s*(.{1,120}?)\s*(?:帮我)?查(?:一下|看|到)?(?:这\p{L}的)?标题吗?[。？?]?/) {
            return (String(source.1), String(key.1))
        }
        return nil
    }

    // A selector can be clear enough to rule out an arbitrary page even
    // when its source, operator or value could not be resolved. This path
    // can only decline a read. It never invents a filter from a phrase.
    private static func unboundPredicate(_ text: String, in operations: [ComponentContextRead]) -> Bool {
        let title = text.contains(/\btitle\b|标题/.ignoresCase())
        let comparison = text.contains(/\bwhere\s+[\p{L}_][\p{L}\p{N}_-]*\s*(?:[<>=]|!=|\bis\b|\bequals?\b)|叫(?:作|做)?\s*\S+\s*的/.ignoresCase())
        let fields = text.matches(of: /\b([a-z_][a-z0-9_-]*)\s*(?:[<>=]|!=|\bis\b|\bequals?\b)/.ignoresCase())
        guard title || comparison || !fields.isEmpty else { return false }
        let named = operations.filter {
            ReadConditions.pagedList($0) && text.localizedCaseInsensitiveContains($0.component)
        }
        guard !named.isEmpty else { return false }
        if comparison { return true }
        if !fields.isEmpty {
            let available = Set(named.flatMap(\.listStringFields).map { $0.lowercased() })
            if fields.contains(where: { available.contains($0.1.lowercased()) }) { return true }
        }
        guard title, text.contains(where: \.isNumber) else { return false }
        // Exclude digits belonging to a source label. Numbered menus and
        // an ordinary request for title/ID columns are still page reads.
        return text.matches(of: /[a-zA-Z][a-zA-Z0-9_-]*/).contains { token in
            token.output.contains(where: \.isNumber) && !named.contains {
                $0.title.localizedCaseInsensitiveContains(String(token.output)) ||
                    $0.localAreaName?.localizedCaseInsensitiveContains(String(token.output)) == true
            }
        }
    }

    // Resolve the entire address against one live list. Neither dropping a
    // workspace suffix nor discarding a possessive prefix is sound.
    private static func names(_ op: ComponentContextRead, _ text: String) -> Bool {
        func list(_ label: String) -> Bool {
            if op.hasListName(label) { return true }
            guard let name = op.descriptor["name"]?.text else { return false }
            return op.explicit && op.title == op.component + " · " + name &&
                op.title.caseInsensitiveCompare(label) == .orderedSame
        }
        let label = text.trimmingCharacters(in: .whitespaces)
        if list(label) { return true }
        guard let area = op.localAreaName, !area.isEmpty else { return false }
        if let split = label.matches(of: /\s+(?:in|under)\s+/.ignoresCase()).last,
           area.caseInsensitiveCompare(String(label[split.range.upperBound...])) == .orderedSame {
            return list(String(label[..<split.range.lowerBound]))
        }
        guard let owner = label.range(of: area, options: [.anchored, .caseInsensitive]),
              let split = label[owner.upperBound...].prefixMatch(of: /(?:['’]s\s+|\s*[的里中]\s*)/.ignoresCase())
        else { return false }
        return list(String(label[split.range.upperBound...]))
    }

    // Replace just the literal of a complete earlier title lookup. Quotes
    // can delimit that value; an embedded instruction or another clause
    // cannot supply the lookup verb, source, or an additional field.
    func revisingTitle(_ text: String) -> Self? {
        guard kind == .title, resolved, exactRecordCommand, text.utf8.count <= 512 else { return nil }
        let replacement: String
        if let edit = text.wholeMatch(of: /(?:please )?(?:find|read|show|check) (?:the )?(?:entry|record|item) titled ([\p{L}\p{N}_-]{1,120}) instead[.!]?/.ignoresCase()) {
            replacement = String(edit.1)
        } else if let edit = text.wholeMatch(of: /请?改查\s*(?:「([^」]+)」|“([^”]+)”|"([^"]+)")[。！]?/) {
            replacement = String(edit.1 ?? edit.2 ?? edit.3 ?? "")
            guard replacement.wholeMatch(of: /[\p{L}_-]{1,120}/) != nil else { return nil }
        } else { return nil }
        var result = self
        result.value = replacement
        return result
    }

    func sameSelector(as next: Self) -> Bool {
        guard resolved, next.resolved, !ordered else { return false }
        var copy = self
        copy.value = next.value
        return copy == next
    }

    // A change of key has no authority of its own. Retain the exact
    // operation and binding version. Both IDs must be unquoted literals.
    func revisingID(_ text: String) -> Self? {
        guard singleID, text.utf8.count <= 512, text == RecallPolicy.direct(text) else { return nil }
        // An explicit old -> new correction can carry the original location
        // forward, never change it or select a different kind of predicate.
        if let change = text.wholeMatch(of: /(?:(?:please )?(?:change|correct) (?:the )?ID from |(?:请)?编号从\s*)([a-zA-Z0-9_-]{2,120})\s*(?:to |改[为成]\s*)([a-zA-Z0-9_-]{2,120})[。.!！]?/.ignoresCase()) {
            var result = self
            let next = change.2
            result.value = change.1 == value && next.contains(where: \.isLetter) &&
                next.contains(where: \.isNumber) ? String(next) : ""
            return result
        }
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

    var resolved: Bool { !value.isEmpty && !targets.isEmpty }

    /// A proposal hint, never a fallback for missing or invalid parameters.
    /// Only copy a literal already present in this user message. Never
    /// materialize a value from history, a record, an edit or a prior turn.
    func titleExample(for location: SourceLocation, in message: String) -> CJ? {
        guard kind == .title, resolved, targets.contains(location), qualifier.isEmpty,
              existenceCheck || exactTitleRead, message.utf8.count <= 4096,
              message.range(of: value, options: .literal) != nil else { return nil }
        let input = CJ.object(["filter": .object(["title": .string(value)]), "limit": .int(1)])
        return matches(input, target: location) ? input : nil
    }

    func matches(_ input: CJ?, target: SourceLocation? = nil) -> Bool {
        guard resolved, let args = input?.objectValue else { return false }
        // Extra predicates can manufacture an empty result even when
        // the requested item exists. Compare the complete selection.
        let selection = args.filter { !["limit", "offset", "fields", "revision"].contains($0.key) }
        if existenceCheck || exactTitleRead {
            guard (args["offset"] ?? .int(0)) == .int(0) else { return false }
            if let fields = args["fields"] {
                let requestedColumn = target.flatMap { self.requestedColumn(for: $0) } ?? self.requestedColumn
                guard existenceCheck || requestedColumn != nil else { return false }
                let names = ["title"] + [requestedColumn].compactMap { $0 }.filter { $0 != "title" }
                guard fields == .array(names.map(CJ.string)) else { return false }
            }
        }
        if singleID {
            // DatasetQuery applies offset after filtering; skipping past
            // the only eligible row must not manufacture an empty answer.
            return (args["offset"] ?? .int(0)) == .int(0) && selection == ["ids": .array([.string(value)])]
        }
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

    func verifiesID(_ row: CJ) -> Bool { singleID && row["id"] == .string(value) }

    func verifiesTitle(_ row: CJ) -> Bool {
        resolved && kind == .title && row["title"] == .string(value) &&
            qualifier.allSatisfy { row[$0.key] == .string($0.value) }
    }

    func proof(for key: String) throws -> String {
        if let keyValue = qualifier.first {
            return try TaskBasis.fingerprint([key, kind.rawValue, value, keyValue.key, keyValue.value])
        }
        return try TaskBasis.fingerprint(kind == .title ? [key, value] : [key, kind.rawValue, value])
    }
}
