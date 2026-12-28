import AidesCore
import Foundation

/// A single host-only commitment to ordered, authorized matches. It neither
/// identifies undisplayed rows nor lets the next turn skip a permission check.
struct HomeOverviewScope: Codable, Equatable, Sendable {
    let digest: String
    let partial: Bool
}

extension HomeOverviewQuery {
    /// When the question names a page, both the page and position must be
    /// verified before an offset can be calculated. No guessing from a
    /// dangling ordinal or interpreting the page number as the item number.
    static func pageSelection(_ text: String) -> (String, Int?)? {
        let chinesePage = text.contains("页") && text.components(separatedBy: "第").dropFirst().contains {
            $0.trimmingCharacters(in: .whitespaces).drop(while: \.isNumber).drop(while: \.isWhitespace).first == "页"
        }
        guard chinesePage || text.split(whereSeparator: { !$0.isLetter }).contains("page") else { return (text, nil) }
        let pattern = #"(?:第\s*[^第页\s]+\s*页|\b[\p{L}\p{N}]+\s+page\b(?!\s+\d)|\bpage\s+\d+\b)"#
        guard let range = text.range(of: pattern, options: .regularExpression) else { return nil }
        var remainder = text
        remainder.removeSubrange(range)
        guard !remainder.contains("页"), !remainder.contains("page") else { return nil }
        let number = text[range].replacingOccurrences(of: "page", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let page: Int
        if let value = Int(number) { page = value }
        else {
            guard let ranks = ordinals(in: number, comparing: true), ranks.count == 1 else { return nil }
            page = ranks[0]
        }
        guard page > 0 && page <= Int.max / HomeOverviewPage.limit else { return nil }
        return (remainder, page)
    }

    /// Within a displayed page ordinals remain local. A larger explicit
    /// ordinal is resolved only against a freshly verified whole list.
    static func ordinals(in text: String, comparing: Bool) -> [Int]? {
        let line = text.folding(options: .widthInsensitive, locale: nil)
        var result: [Int] = []
        for suffix in line.components(separatedBy: "第").dropFirst() {
            let token = suffix.drop(while: \.isWhitespace)
            let digits = token.prefix(while: \.isNumber)
            if !digits.isEmpty, token.dropFirst(digits.count).first == "次" { continue }
            guard !digits.isEmpty, digits.count <= 12,
                  token.dropFirst(digits.count).first.map({ !".、,/-~至到".contains($0) }) != false else { return nil }
            if let value = Int(digits), value > 0 {
                result.append(value)
            } else {
                // Foundation can accept a partial or malformed number. Only
                // accept a positive integer whose complete spelling round-trips.
                let number = NumberFormatter()
                number.locale = Locale(identifier: "zh_CN")
                number.numberStyle = .spellOut
                guard let value = number.number(from: String(digits)), value.intValue > 0,
                      let spelled = number.string(from: value),
                      spelled.replacingOccurrences(of: "〇", with: "零") ==
                      digits.replacingOccurrences(of: "〇", with: "零") else { return nil }
                result.append(value.intValue)
            }
        }
        let names = ["first", "second", "third", "fourth", "fifth", "sixth", "seventh", "eighth",
                     "ninth", "tenth", "eleventh", "twelfth", "thirteenth", "fourteenth",
                     "fifteenth", "sixteenth", "seventeenth", "eighteenth", "nineteenth", "twentieth"]
        let words = line.split { !$0.isLetter && !$0.isNumber }
        // Cardinal pairs are positions only when explicitly attached
        // to a row noun. Never compare an entire page on a failed parse.
        if comparing, result.isEmpty,
           let i = words.firstIndex(where: { ["items", "entries", "rows", "positions", "results"].contains($0) }),
           i + 3 < words.count, ["and", "versus", "vs"].contains(words[i + 2]) {
            let a = words[i + 1], b = words[i + 3]
            if !names.contains(String(a)), !names.contains(String(b)) {
                let number = NumberFormatter()
                number.locale = Locale(identifier: "en_US")
                number.numberStyle = .spellOut
                func position(_ token: Substring) -> Int? {
                    (1...HomeOverviewPage.limit).first { String($0) == token || number.string(from: NSNumber(value: $0)) == String(token) }
                }
                guard let left = position(a), let right = position(b), left != right,
                      !words.dropFirst(i + 4).contains(where: { position($0) != nil || names.contains(String($0)) })
                else { return nil }
                return [left, right]
            }
        }
        for (index, word) in words.enumerated() {
            let digits = word.prefix(while: \.isNumber)
            if !digits.isEmpty, ["st", "nd", "rd", "th"].contains(word.dropFirst(digits.count)) {
                guard let value = Int(digits), value > 0, digits.count <= 12 else { return nil }
                let number = NumberFormatter()
                number.locale = Locale(identifier: "en_US")
                number.numberStyle = .ordinal
                number.usesGroupingSeparator = false
                guard number.string(from: NSNumber(value: value)) == String(word) else { return nil }
                result.append(value)
                continue
            }
            guard let rank = names.firstIndex(of: String(word)) else {
                if word.hasSuffix("tieth") || word == "hundredth" || word == "thousandth" { return nil }
                continue
            }
            // A compound ordinal must not become its final component. Ask
            // for digits rather than guessing the value of a longer phrase.
            let preceding = words[..<index].suffix(2)
            if preceding.contains(where: { ["twenty", "thirty", "forty", "fifty", "sixty", "seventy", "eighty", "ninety", "hundred", "thousand"].contains($0) }) { return nil }
            if rank >= HomeOverviewPage.limit || comparing || words.count == 1 ||
                (index + 1 < words.count && ["one", "item", "task", "entry", "result", "job", "row"].contains(words[index + 1])) ||
                (index == 1 && words.count == 2 && words.first == "the") {
                result.append(rank + 1)
            }
        }
        return result
    }
}

extension HomeOverviewPage {
    enum ScopeIssue: Sendable, Equatable { case changed, ambiguous, narrow, unavailable, uncertainFilter }

    var completeForModel: Bool {
        guard issue == nil, !receiptOnly, !needsExternalReceipt, replyCount == nil, !retryAdvice, !hasMore, !continuation, !unresolvedDevice,
              !countOnly, !wantsPriority, relation == nil,
              !rows.contains(where: { $0.connectionMatch != nil }) else { return false }
        return focus == .general || ((focus == .detail || focus == .review || focus == .progress) && !rows.isEmpty)
    }
}

/// Keep one display page plus opaque version keys, never a second list of
/// source bodies or labels. A continuation counts earlier matches as well.
struct HomeOverviewScan {
    let absolute: Int?
    private let start: Int
    private var matches = 0
    private var originIDs: [String: UUID] = [:]
    private var keys: [String] = []
    private var firstDue: Date?
    private var tied = false

    init(absolute: Int?, start: Int) {
        self.absolute = absolute
        self.start = start
    }

    mutating func add(_ row: HomeOverviewRow, to page: inout HomeOverviewPage, in state: ServerState) {
        let item = row.item
        let reference = row.task?.reference
        if let item { page.aggregateItems.insert(item.version) }
        else if let task = row.task { page.aggregateTasks[task.reference.taskID] = task.offset }
        let key = [item?.version ?? "", reference?.version ?? "", row.task?.authorization ?? ""]
        if state.automaticEpochs?.isEmpty == false, let task = reference?.taskID ?? item?.taskID {
            let related = item.flatMap { state.homeAgent?.entries[$0.version]?.hold?.related } ?? []
            page.scopeEpochs.merge(state.homeSourceEpochs([task] + related)) { _, latest in latest }
        }
        if keys.isEmpty, page.deviceRole == .origin { page.verifiedOrigin = row.task?.origin }
        if page.origins != nil {
            if let name = row.task?.origin, let task = reference?.taskID, let id = state.context.requests[task]?.deviceID,
               (originIDs[name] == nil || originIDs[name] == id), (originIDs[name] != nil || originIDs.count < HomeOverviewPage.limit) {
                originIDs[name] = id
                page.origins?[name, default: 0] += 1
            } else {
                page.issue = .narrow
            }
        }
        if let deadline = item?.homeDecisionDeadline {
            if deadline == firstDue { tied = true }
            if deadline < (firstDue ?? .distantFuture) { firstDue = deadline; tied = false }
        }
        if page.replyCount != nil && row.task?.status == .completed {
            // Count only the approved reply records that passed
            // homeOverviewTask. The original scope still includes each one.
            page.replyCount? += 1
        } else if let absolute {
            if keys.count == absolute { page.rows = [row] }
        } else {
            if matches >= start {
                if page.rows.count < HomeOverviewPage.limit { page.rows.append(row) }
                else { page.hasMore = true }
            }
            matches += 1
        }
        keys.append(key.joined(separator: "/"))
    }

    func finish(_ page: inout HomeOverviewPage, previous: HomeOverviewScope?, rechecking: Bool,
                exact: Bool) {
        let scope = HomeOverviewScope(digest: Host.digest(keys.joined(separator: "|")),
                                      partial: keys.count > HomeOverviewPage.limit)
        page.scope = scope
        page.totalMatches = keys.count
        if keys.isEmpty && page.hasUnverifiedTerms && !rechecking {
            page.scope = nil
            page.totalMatches = nil
            page.issue = .uncertainFilter
        } else if rechecking && scope != previous {
            page.issue = .changed
            page.rows = []
            page.hasMore = false
        } else if let absolute {
            if page.rows.isEmpty { page.issue = .unavailable }
            else { page.priorPositions = [absolute] }
        } else if rechecking && !page.continuation && !page.countOnly && page.replyCount == nil && scope.partial {
            page.issue = .narrow
            page.rows = []
            page.hasMore = false
        } else if exact && keys.count > 1 || page.rows.contains(where: { ($0.connectionMatch?.count ?? 0) > 1 }) {
            page.issue = .ambiguous
        }
        if let firstDue, !tied, !page.continuation {
            page.firstDeadline = page.rows.first?.item?.homeDecisionDeadline == firstDue
        }
    }
}

extension HomeAgentItem {
    var homeDecisionDeadline: Date? {
        guard kind == .meeting || kind == .approval else { return nil }
        return [eventDate, expiresAt].compactMap { $0 }.min()
    }
}

/// Indexes into the device's own committed turns. This cannot authorize a
/// read. The host reconstructs the exact search and verifies the complete
/// ordered scope before treating an offset as a continuation.
struct HomeOverviewAnchor: Codable, Equatable, Sendable {
    let scope: HomeOverviewScope
    let cursor: HomeOverviewCursor
    // A role alone can complete an already named, still paired device.
    // Retain no name or new task data. Recheck both the typed label in
    // the user's original turn and the device identity after reconnect.
    struct Device: Codable, Equatable, Sendable {
        let turn: Int
        let id: UUID
    }
    var awaitingRole: Device?
}

/// Final restrictions of the search, not a history of partially parsed
/// amendments. The original turn still supplies the title and operation.
/// A stored device is a constraint, never a substitute for a live grant.
struct HomeSearchRestrictions: Codable, Equatable, Sendable {
    let states: [WorkStatus]
    let recent: Bool
    let role: HomeOverviewQuery.DeviceRole?
    let device: UUID?
    let assignedTarget: UUID?
    let exclusion: HomeExclusion?

    init(query: HomeOverviewQuery, selected: UUID?) {
        states = query.statuses.sorted { $0.rawValue < $1.rawValue }
        recent = query.recent
        role = query.deviceRole
        device = selected
        assignedTarget = query.assignedTarget
        exclusion = query.exclusion
    }
}

struct HomeOverviewCursor: Codable, Equatable, Sendable {
    let search: Int
    var page: Int
    var shown: Int
    var exceptions: Bool
    var targetFilter: Int?
    var originFilter: Int?
    var statusFilter: Int?
    var restrictions: HomeSearchRestrictions?
}

extension HomeAgentLedger.Conversation {
    mutating func remember(_ page: HomeOverviewPage, question: String, independentText: Bool = false) {
        let index = value.turns.count
        pendingOrigin = page.devicePrompt?.anchor
        pendingLookup = page.devicePrompt?.index
        if case .lookup(_, _, let restrictions, let subset) = page.devicePrompt {
            pendingRestrictions = restrictions
            pendingSubset = subset
        } else {
            pendingRestrictions = nil
            pendingSubset = nil
        }
        if page.unresolvedDevice || page.issue == .uncertainFilter {
            overviewCursor = nil
            overviewScope = nil
            previousList = nil
            return
        }
        // A term in a definition or translation is not a new task
        // selection. Keep the old scope for an explicit, rechecked return.
        if independentText, page.focus == .general, !HomeReplyHistory.freshTopic(question) { return }
        let subject = HomeWorkspaceLanguage.subject(question)
        let single = subject.label != nil && !subject.ambiguous && page.totalMatches == 1 && page.issue == nil
        let choosing = page.namedLookup && page.issue == .ambiguous
        if HomeReplyHistory.freshTopic(question) || subject.ambiguous || (subject.label != nil && !single && !choosing) {
            previousList = nil
        } else if !page.continuation && (single || choosing) {
            // A namesake choice is a separate selection. Preserve the
            // actual population, even when all but one (or all) replied.
            // Never turn a named result into the previous list.
            if let scope = overviewScope, let cursor = overviewCursor, value.turns.indices.contains(cursor.search),
               HomeWorkspaceLanguage.subject(value.turns[cursor.search].question).label == nil,
               cursor.exceptions || cursor.shown > 1 || scope.partial {
                previousList = HomeOverviewAnchor(scope: scope, cursor: cursor)
            }
        } else if !page.continuation && (page.focus == .progress || page.focus == .review) {
            previousList = nil
        }
        if HomeReplyHistory.freshTopic(question) || (!page.continuation && (subject.ambiguous || subject.label != nil)) {
            // Explicitly switching subjects ends the old selection, even
            // when a missing or ambiguous name cannot start a new search.
            overviewCursor = nil
            overviewScope = nil
        }
        if page.continuation {
            guard page.issue == nil, !page.rows.isEmpty, var cursor = overviewCursor else { return }
            cursor.page = index
            cursor.shown += page.rows.count
            overviewCursor = cursor
        } else if page.focus == .review || page.focus == .progress {
            let original = page.refreshedSearch ?? index
            overviewScope = page.scope
            overviewCursor = page.scope.map { _ in
                HomeOverviewCursor(search: original, page: index, shown: page.rows.count, exceptions: page.replyCount != nil, targetFilter: page.targetFilter, originFilter: page.originFilter, statusFilter: page.statusFilter, restrictions: page.restrictions)
            }
        } else if page.replyCount != nil, page.issue == nil, let saved = page.coverageCursor ?? overviewCursor {
            overviewScope = page.scope
            previousList = nil
            overviewCursor = HomeOverviewCursor(search: saved.search, page: index, shown: page.rows.count, exceptions: true, targetFilter: saved.targetFilter, originFilter: saved.originFilter, statusFilter: saved.statusFilter, restrictions: page.restrictions)
        }
    }
}
