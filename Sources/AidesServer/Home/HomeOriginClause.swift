import AidesCore
import Foundation

/// Bind only a complete name governed by an origin cue. The search
/// still resolves the resulting name to a single paired device at use
/// time and checks the task's recorded device ID, including on replay.
struct HomeOriginClause {
    let name: String?
    let blocked: Bool
    let predicate: String

    init(_ text: String, aliases: [String]) {
        let english = /\b(?:from|(?:start(?:ed)?|launch(?:ed)?|submit(?:ted)?|creat(?:ed|e)|initiat(?:ed|e)|sent|raised|originat(?:ed|ing))\s+(?:on|by|via|using))\s+(?:my\s+|the\s+)?$/
        let chinese = /(?:从|来自|由|在|发起(?:端|设备)(?:为|是))\s*$/
        let trailing = /^\s*上?\s*(?:发起|发出|提交|创建)/
        let source = text.contains(/\b(?:from|submit(?:ted)?|start(?:ed)?|initiat(?:ed|e)|launch(?:ed)?|created|sent|originating)\b|来自|发起|提交|发出|创建/)
        var candidates: [(String, Range<String.Index>)] = []
        if source {
            for alias in aliases {
                let label = alias.lowercased()
                guard !label.isEmpty, let range = text.range(of: label, options: .literal) else { continue }
                let before = text[..<range.lowerBound], after = text[range.upperBound...]
                let prefix = before.contains(english) || before.contains(chinese)
                let suffix = after.contains(trailing)
                guard prefix || suffix else { continue }
                // No partial alias, including a hyphenated identifier.
                if !prefix, let c = before.last, c.isASCII && (c.isLetter || c.isNumber || "-_".contains(c)) { continue }
                if let c = after.first, !c.isWhitespace && !"，、。.!?,;；？！".contains(c),
                   !suffix && !after.hasPrefix("的") { continue }
                if prefix && !suffix {
                    let tail = after.prefix { !",.;?!，。！？；".contains($0) }.trimmingCharacters(in: .whitespaces)
                    if let first = tail.split(whereSeparator: { $0.isWhitespace }).first {
                        let token = String(first)
                        let syntax = HomeOverviewQuery.grammar.union(HomeWorkspaceLanguage.scopeTokens)
                        // A space need not end a multiword name in any script.
                        // Accept a new clause only at a grammatical boundary.
                        if first.first?.isASCII == true {
                            guard syntax.contains(token) || token.contains(/^(?:did|had|got|received?|get|who|answered|instead|originally|yet|remain(?:s|ed)?|whose)$/) else { continue }
                        } else if !tail.hasPrefix("的") && !tail.hasPrefix("上") {
                            continue
                        }
                    }
                }
                candidates.append((HomeOverviewQuery.key(alias), range))
            }
        }
        // Negation and alternatives are not positive source filters. A
        // choice between devices needs a role or a fresh explicit query.
        if source && text.contains(/\b(?:not|except|excluding|neither|either)\s+(?:from|on|by|submitted|started)\b|(?:不(?:是|要|含|包括)|并非|排除|除去)[^，。？！]{0,32}(?:来自|发起|提交|创建)|不(?:从|由|来自|发起|提交|创建)|(?:还是|或者)[^，。？！]{0,32}(?:发起|提交|创建)/) {
            blocked = true
            name = nil
            predicate = text
            return
        }
        // A shorter alias embedded in a longer one is not a second
        // candidate unless the remainder itself forms a status predicate.
        let complete = candidates.filter { candidate in
            !candidates.contains { other in
                guard other.1 != candidate.1, other.1.lowerBound <= candidate.1.lowerBound,
                      other.1.upperBound >= candidate.1.upperBound else { return false }
                let difference = String(text[candidate.1.upperBound..<other.1.upperBound])
                return HomeWorkspaceLanguage(difference).states.isEmpty
            }
        }
        guard complete.count == 1, let (key, range) = complete.first else {
            blocked = complete.count > 1
            name = nil
            predicate = text
            return
        }
        let remaining = text.replacingCharacters(in: range, with: " ")
        // A postposition can govern several names. The last complete
        // name is not the only subject in that case.
        let joint = text[..<range.lowerBound].contains(/(?:和|与|及|、|或者|还是|\b(?:or|nor|and)\b)\s*$/) &&
            text[range.upperBound...].contains(trailing)
        blocked = joint || remaining.contains(/\b(?:or|nor)\s+[\p{L}-]+\s*(?:\?|$)|(?:来自|发起|提交)[^，。！？]{0,20}(?:还是|或者)/) &&
            HomeWorkspaceLanguage(remaining).states.isEmpty
        name = key
        predicate = HomeWorkspaceLanguage(key).states.isEmpty ? text : remaining
    }
}

extension HomeOriginClause {
    /// Assignment is a second condition on a request, not a different
    /// candidate set. Separate its governed noun before interpreting
    /// status or scope. An unresolved assignment cannot fall back to a
    /// successful match on just the initiating device.
    enum Assignment {
        case invalid
        case resolved(HomeOriginClause, UUID)
    }

    static func assignment(_ text: String, devices: [(id: UUID, name: String)]) -> Assignment? {
        let prefix = /\b(?:targeted at|assigned to(?: run on)?|targeting|target device(?: is| was)?|to run on|sent to)\s+(?:the\s+)?|(?:目标(?:设备|端)?(?:为|是)|目标设备|指定设备|分配给|指定|交给)\s*(?:为|是)?\s*/
        let location = /在\s*(?=[^，。！？、；,;]{1,64}?\s*上?(?:执行|运行))/
        let marks = text.matches(of: prefix) + text.matches(of: location)
        guard !marks.isEmpty else { return nil }
        guard marks.count == 1, let marker = marks.first else { return .invalid }
        let tail = text[marker.range.upperBound...]
        let isLocation = marker.output.first == "在"
        // Do not interpret “currently running” or a writing request as a
        // device. An actual target must be a complete authorized alias.
        let hits = devices.compactMap { device -> (UUID, String.Index)? in
            let name = device.name.lowercased()
            guard !name.isEmpty, tail.hasPrefix(name) else { return nil }
            var end = tail.index(tail.startIndex, offsetBy: name.count)
            let predicate = tail[end...].prefixMatch(of: /^\s*上?(?:执行|运行)/)
            if isLocation && predicate == nil { return nil }
            if let predicate { end = predicate.range.upperBound }
            let remaining = tail[end...].trimmingCharacters(in: .whitespaces)
            guard remaining.isEmpty ||
                remaining.contains(/^(?:[,;，、；的吗呢]|并|且|和|由|从|(?:from|submitted|started|created|launched|and|that|which|but|are|were|is|was)\b)/) else { return nil }
            return (device.id, end)
        }
        let hasOrigin = text.contains(/\b(?:from|submitted|started|launched|originated|originating)\b|发起|提交|来自/)
        guard hits.count == 1, let (id, end) = hits.first else { return hasOrigin ? .invalid : nil }
        let remainder = text.replacingCharacters(in: marker.range.lowerBound..<end, with: " ")
        let source = Self(remainder, aliases: devices.map(\.name))
        guard !source.blocked, !remainder.contains(/\b(?:not|nor|neither|either|or|excluding|except)\b|不含|排除|不(?:是|要|由)|并非|(?:或|还是)/) else { return .invalid }
        var predicate = remainder
        if let name = source.name {
            let origins = devices.filter { HomeOverviewQuery.key($0.name) == name }
            guard origins.count == 1, let sender = origins.first,
                  let range = remainder.range(of: sender.name.lowercased(), options: .literal) else { return .invalid }
            predicate.replaceSubrange(range, with: " ")
        } else if hasOrigin { return .invalid }
        predicate = predicate.replacing(/^(?:check\s+|核对|查一下|查看)/, with: " ")
            .replacing(/并且|且/, with: " ")
        guard HomeListIntent.containsOnlyPredicates(predicate) else { return .invalid }
        return .resolved(source, id)
    }
}

extension ServerState {
    func homeTurn(_ text: String, initial: Bool) -> HomeTurnIntent {
        guard text.lowercased().contains(/\b(?:from|start(?:ed)?|launch(?:ed)?|submit(?:ted)?|initiate(?:d)?|created|sent|originating|assigned|target(?:ed|ing)?|to run on)\b|来自|发起|提交|发出|创建|目标|指定|执行|运行|分配给|交给/) else {
            return HomeTurnIntent(text, initial: initial)
        }
        let paired = app.devices.compactMap { row -> (id: UUID, name: String)? in
            guard (try? requirePairedDevice(row.id)) != nil, let name = homeOverviewDeviceName(row.id) else { return nil }
            return (row.id, name)
        }
        return HomeTurnIntent(text, initial: initial, devices: paired)
    }
}
