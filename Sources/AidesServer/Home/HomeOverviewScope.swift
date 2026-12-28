import AidesCore
import Foundation

/// A single host-only commitment to ordered, authorized matches. It neither
/// identifies undisplayed rows nor lets the next turn skip a permission check.
struct HomeOverviewScope: Codable, Equatable, Sendable {
    let digest: String
    let partial: Bool
}

extension HomeOverviewQuery {
    /// Within a displayed page ordinals remain local. A larger explicit
    /// ordinal is resolved only against a freshly verified whole list.
    static func ordinals(in text: String) -> [Int] {
        let names = ["ninth", "tenth", "eleventh", "twelfth", "thirteenth", "fourteenth",
                     "fifteenth", "sixteenth", "seventeenth", "eighteenth", "nineteenth", "twentieth"]
        let digits = Array("零一二三四五六七八九")
        var result: [Int] = []
        for suffix in text.components(separatedBy: "第").dropFirst() {
            let token = suffix.drop(while: \.isWhitespace)
            let number = token.prefix(while: \.isNumber)
            if !number.isEmpty, let value = Int(number) { result.append(value); continue }
            let word = token.prefix { digits.contains($0) || $0 == "十" }
            guard !word.isEmpty else { continue }
            if let split = word.firstIndex(of: "十") {
                let tens = word[..<split].first.flatMap { digits.firstIndex(of: $0) } ?? 1
                let units = word[word.index(after: split)...].first.flatMap { digits.firstIndex(of: $0) } ?? 0
                result.append(tens * 10 + units)
            } else if let digit = word.first, let value = digits.firstIndex(of: digit) { result.append(value) }
        }
        for word in text.split(whereSeparator: { !$0.isLetter && !$0.isNumber }) {
            if let index = names.firstIndex(of: String(word)) { result.append(index + 9) }
            let number = word.prefix(while: \.isNumber)
            if let value = Int(number), ["st", "nd", "rd", "th"].contains(String(word.dropFirst(number.count))) {
                result.append(value)
            }
        }
        return result
    }
}

extension HomeOverviewPage {
    enum ScopeIssue: Sendable, Equatable { case changed, ambiguous, narrow, unavailable }

    var completeForModel: Bool {
        guard issue == nil, !hasMore, !continuation, !unresolvedDevice,
              !countOnly, !wantsPriority, relation == nil,
              !rows.contains(where: { $0.connectionMatch != nil }) else { return false }
        return focus == .general || ((focus == .detail || focus == .review || focus == .progress) && !rows.isEmpty)
    }
}

/// Keep one display page plus opaque version keys, never a second list of
/// source bodies or labels. A continuation counts earlier matches as well.
struct HomeOverviewScan {
    let absolute: Int?
    private var keys: [String] = []
    private var firstDue: Date?
    private var tied = false

    init(absolute: Int?) { self.absolute = absolute }

    mutating func add(_ row: HomeOverviewRow, seen: Bool, to page: inout HomeOverviewPage, in state: ServerState) {
        let item = row.item
        let reference = row.task?.reference
        let key = [item?.version ?? "", reference?.version ?? "", row.task?.authorization ?? ""]
        if state.automaticEpochs?.isEmpty == false, let task = reference?.taskID ?? item?.taskID {
            let related = item.flatMap { state.homeAgent?.entries[$0.version]?.hold?.related } ?? []
            page.scopeEpochs.merge(state.homeSourceEpochs([task] + related)) { _, latest in latest }
        }
        if let deadline = item?.homeDecisionDeadline {
            if deadline == firstDue { tied = true }
            if deadline < (firstDue ?? .distantFuture) { firstDue = deadline; tied = false }
        }
        if let absolute {
            if keys.count == absolute { page.rows = [row] }
        } else if !seen {
            if page.rows.count < HomeOverviewPage.limit { page.rows.append(row) }
            else { page.hasMore = true }
        }
        keys.append(key.joined(separator: "/"))
    }

    func finish(_ page: inout HomeOverviewPage, previous: HomeOverviewScope?, rechecking: Bool,
                exact: Bool) {
        let scope = HomeOverviewScope(digest: Host.digest(keys.joined(separator: "|")),
                                      partial: keys.count > HomeOverviewPage.limit)
        page.scope = scope
        page.totalMatches = keys.count
        if rechecking && scope != previous {
            page.issue = .changed
            page.rows = []
            page.hasMore = false
        } else if let absolute {
            if page.rows.isEmpty { page.issue = .unavailable }
            else { page.priorPositions = [absolute] }
        } else if rechecking && !page.continuation && !page.countOnly && scope.partial {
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
