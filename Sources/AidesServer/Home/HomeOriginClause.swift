import AidesCore
import Foundation

/// Bind only a complete name governed by an origin cue. The search
/// still resolves the resulting name to a single paired device at use
/// time and checks the task's recorded device ID, including on replay.
struct HomeOriginClause {
    let name: String?
    let blocked: Bool
    let predicate: String

    private init(route: HomeTaskRoute) {
        name = route.origin
        blocked = false
        predicate = route.predicate
    }

    init(_ text: String, aliases: [String]) {
        let english = /\b(?:from|(?:start(?:ed)?|launch(?:ed)?|submit(?:ted)?|creat(?:ed|e)|initiat(?:ed|e)|sent|raised|originat(?:ed|ing))\s+(?:on|by|via|using))\s+(?:my\s+|the\s+)?$/
        let chinese = /(?:从|来自|由|在|发起(?:端|设备)(?:为|是))\s*$/
        let trailing = /^\s*上?\s*(?:发起|发出|提交|创建)/
        let source = text.contains(/\b(?:from|originated|submit(?:ted)?|start(?:ed)?|initiat(?:ed|e)|launch(?:ed)?|created|sent|originating)\b|来自|发起|提交|发出|创建/)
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
        // Once a complete alias is bound, even a suffix that resembles
        // a state belongs to that name. Equal aliases stay ambiguous.
        let complete = candidates.filter { candidate in
            !candidates.contains { other in
                other.1 != candidate.1 && other.1.lowerBound <= candidate.1.lowerBound &&
                    other.1.upperBound >= candidate.1.upperBound
            }
        }
        guard complete.count == 1, let (key, range) = complete.first else {
            blocked = complete.count > 1
            name = nil
            predicate = text
            return
        }
        let remaining = text.replacingCharacters(in: range, with: " ")
        // Assignment has already consumed its operand. An exact title
        // cannot erase another device whose role remains unresolved.
        let unbound = aliases.contains { alias in
            let literal = alias.lowercased()
            guard !literal.isEmpty else { return false }
            return remaining.ranges(of: literal).contains { range in
                func attached(_ c: Character?) -> Bool {
                    guard let c else { return false }
                    return c.isASCII && (c.isLetter || c.isNumber || "-_".contains(c))
                }
                return !attached(remaining[..<range.lowerBound].last) && !attached(remaining[range.upperBound...].first)
            }
        }
        // A postposition can govern several names. The last complete
        // name is not the only subject in that case.
        let joint = text[..<range.lowerBound].contains(/(?:和|与|及|、|或者|还是|\b(?:or|nor|and)\b)\s*$/) &&
            text[range.upperBound...].contains(trailing)
        // Do not resolve a second alias as an ordinary search term
        // after consuming the first one, even with a separate state filter.
        let next = text[range.upperBound...]
        let alternate = next.contains(/^\s*(?:\b(?:or|nor)\b|或者|还是)/) ||
            (next.contains(/^\s*(?:\band\b|和|与|及|、)/) && aliases.contains { candidate in
                let other = candidate.lowercased()
                return !other.isEmpty && next.contains(other)
            })
        blocked = joint || alternate || unbound || remaining.contains(/\b(?:or|nor)\s+[\p{L}-]+\s*(?:\?|$)|(?:来自|发起|提交)[^，。！？]{0,20}(?:还是|或者)/) &&
            HomeWorkspaceLanguage(remaining).states.isEmpty
        name = key
        // An exact device name is a noun, never a time or status
        // predicate. Keep the key for ID resolution on every replay.
        predicate = remaining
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

    /// Use the very same marker for a known assignment and for a
    /// missing argument. "To run on" is part of the operator, never
    /// part of the user's proposed device name.
    static var targetPrefix: Regex<Substring> {
        /\b(?:(?:set|change|switch) (?:the )?target(?: device)?(?: filter)? to|targeted at|assigned to(?: run on)?|targeting|target(?: device)?(?: is| was)?|(?:scheduled )?to run on|sent to)\s+(?:the\s+)?|(?:执行(?:目标|设备)|目标(?:设备|端)?|指定设备|分配给|指定|交给)\s*(?:为|是|在|也是|改为|改成|换成)?\s*/
    }

    static var targetAscription: Regex<Substring> {
        /\bas\s+(?:(?:the|their|its)\s+)?(?:execution\s+)?target(?: device)?\b/
    }

    /// A state such as 正在运行 has no device operand. Locate only
    /// the nearest site phrase, not the 在 of 现在 across a whole clause.
    static func sites(in text: String) -> [Regex<Substring>.Match] {
        guard text.contains("执行") || text.contains("运行") else { return [] }
        let marker = /(?:安排在|要到|在|到)\s*(?=\s*[^在到，。！？、；,;]{1,64}?\s*上?(?:执行|运行))/
        return text.matches(of: marker).filter { match in
            let prefix = text[..<match.range.lowerBound]
            if match.output.first == "在", prefix.last == "现" || prefix.last == "正" { return false }
            let suffix = text[match.range.upperBound...]
            guard let verb = suffix.firstMatch(of: /上?(?:执行|运行)/) else { return false }
            return !suffix[..<verb.range.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }

    struct Argument {
        let role: HomeOverviewQuery.DeviceRole
        let range: Range<String.Index>
        let value: String
    }

    static func arguments(_ body: String) -> [Argument] {
        var result: [Argument] = []
        if let cue = body.firstMatch(of: targetPrefix) {
            let tail = body[cue.range.upperBound...]
            let noun = tail.prefixMatch(of: /^\s*[我你他她它]们?的/)?.range.upperBound ?? tail.startIndex
            let boundary = tail[noun...].firstMatch(of: /\s+(?:and|that|which|were|was|is|are|have|has|from)\b|[,;.?!，。；、！？]|的/)
            let end = boundary?.range.lowerBound ?? body.endIndex
            let argument = String(tail[..<end])
            if (1...64).contains(argument.count) {
                result.append(.init(role: .target, range: cue.range.lowerBound..<end, value: argument))
            }
        }
        let initiator = /\b(?:(?:started|initiated|start|submitted|created|originated)\s+(?:on|by|from)|from)\s+(.{1,64}?)(?=\s+(?:(?:and|that|which|were|was|is|are|have|has|assigned|targeted|with)\b)|[,;.?!]|$)|(?:由|从|来自|只看|只查|^)\s*([^、，,。！？；;]{1,48}?)\s*(?:上?(?:发起|提交|创建)(?:的|[，,、]|$))|(?:来自|发起(?:端|设备)(?:为|是))\s*((?:[我你他她它]们?的)?[^、，,。！？；;]{1,48}?)的/
        if let cue = body.firstMatch(of: initiator), let term = cue.1 ?? cue.2 ?? cue.3 {
            result.append(.init(role: .origin, range: cue.range, value: String(term)))
        }
        return result
    }

    /// Bind a target on either side of its name. A shared subject
    /// ("X as origin and target") contributes two independent constraints.
    /// Strip only the governed clause. Unconsumed names and unsupported
    /// modifiers must not fall back to matching the union of display names.
    static func route(_ text: String, devices: [HomeTaskRoute.Device]) -> Assignment? {
        guard let route = HomeTaskRoute(text, devices: devices) else { return nil }
        return .resolved(Self(route: route), route.target)
    }

    static func assignment(_ text: String, devices: [(id: UUID, name: String)]) -> Assignment? {
        if let pair = route(text, devices: devices) { return pair }
        let targetCue = text.contains(/\b(?:target(?:ed|ing)?|assigned to|(?:scheduled )?to run on|sent to|both roles)\b|目标|指定|分配给|交给|执行设备/)
        let sites = Self.sites(in: text)
        guard targetCue || !sites.isEmpty else { return nil }
        let hasOrigin = text.contains(/\b(?:from|submitted|started|launched|origin(?:ated|ating)?)\b|发起|提交|来自/)
        let prefix = Self.targetPrefix
        let suffix = /^\s*(?:(?:is|was)\s+(?:(?:the|their|its)\s+)?target(?: device)?\b|(?:是|为)(?:执行)?目标(?:设备)?)/
        let shared = /^\s*(?:(?:as|is|was)\s+(?:both\s+)?(?:the\s+)?(?:origin and (?:the )?target|target and (?:the )?origin)\b|in both roles\b|(?:既是|同时是|是)(?:发起端|发起设备)(?:也是|和|又是)(?:执行目标|目标设备))/
        let markers = text.matches(of: prefix) + sites
        var candidates: [(UUID, Range<String.Index>, Bool)] = []
        for device in devices {
            let name = device.name.lowercased()
            guard !name.isEmpty else { continue }
            for nameRange in text.ranges(of: name) {
                let before = text[..<nameRange.lowerBound]
                let after = text[nameRange.upperBound...]
                if let marker = markers.first(where: { $0.range.upperBound == nameRange.lowerBound }) {
                    let predicate = after.prefixMatch(of: /^\s*上?(?:执行|运行)/)
                    if !targetCue, predicate == nil { continue }
                    let recipient = marker.output.contains("交给") ? after.prefixMatch(of: /^\s*处理/) : nil
                    let end = predicate?.range.upperBound ?? recipient?.range.upperBound ?? nameRange.upperBound
                    let remaining = text[end...].trimmingCharacters(in: .whitespaces)
                    guard remaining.isEmpty ||
                        remaining.contains(/^(?:[,;，、；的吗呢]|并|且|和|由|从|(?:from|submitted|started|created|launched|and|that|which|but|are|were|is|was|instead)\b)/) else { continue }
                    candidates.append((device.id, marker.range.lowerBound..<end, false))
                } else {
                    if let c = before.last, c.isASCII && (c.isLetter || c.isNumber || "-_".contains(c)) { continue }
                    let pair = after.prefixMatch(of: shared)
                    let ascribed = after.drop(while: \.isWhitespace).prefixMatch(of: Self.targetAscription)
                    guard let end = pair?.range.upperBound ?? ascribed?.range.upperBound ??
                        after.prefixMatch(of: suffix)?.range.upperBound else { continue }
                    let start = before.firstMatch(of: /以\s*$/)?.range.lowerBound ?? nameRange.lowerBound
                    candidates.append((device.id, start..<end, pair != nil))
                }
            }
        }
        guard candidates.count == 1, let (id, range, same) = candidates.first else {
            return hasOrigin || !candidates.isEmpty || text.contains(/\bboth roles\b/) ||
                (markers.isEmpty && text.contains(/\bas (?:the |their )?target\b|(?:执行)?目标(?:为|是|设备|端)/)) ? .invalid : nil
        }
        var remainder = text.replacingCharacters(in: range, with: " ")
        guard !remainder.contains(/\b(?:target|assigned to|not|nor|neither|either|or|excluding|except)\b|目标|不含|排除|不(?:是|要|由)|并非|(?:或|还是)/) else { return .invalid }
        if same {
            guard let named = devices.first(where: { $0.id == id }),
                  !remainder.contains(/\b(?:from|origin)\b|发起/) else { return .invalid }
            remainder += " from " + named.name.lowercased()
        }
        let source = Self(remainder, aliases: devices.map(\.name))
        guard !source.blocked else { return .invalid }
        var predicate = remainder
        if let name = source.name {
            let origins = devices.filter { HomeOverviewQuery.key($0.name) == name }
            guard origins.count == 1, let sender = origins.first,
                  let range = remainder.range(of: sender.name.lowercased(), options: .literal) else { return .invalid }
            predicate.replaceSubrange(range, with: " ")
        } else if hasOrigin { return .invalid }
        predicate = predicate.replacing(/^(?:check\s+|核对|查一下|查看|改(?:查|看|为))|\binstead\b/, with: " ")
            .replacing(/并且|且|任务里|那一项|这一项|哪一项|反过来|重新|安排/, with: " ")
        let remainderSyntax = HomeWorkspaceLanguage(predicate).withoutListReferences
            .replacing(HomeListIntent.subsetCue, with: " ")
        guard HomeListIntent.containsOnlyPredicates(remainderSyntax) else { return .invalid }
        return .resolved(source, id)
    }
}

extension ServerState {
    func homeTurn(_ text: String, initial: Bool) -> HomeTurnIntent {
        guard text.lowercased().contains(/\b(?:from|start(?:ed)?|launch(?:ed)?|submit(?:ted)?|initiate(?:d)?|created|sent|origin(?:ating)?|assigned|both roles|target(?:ed|ing)?|to run on)\b|来自|发起|提交|发出|创建|目标|指定|执行|运行|分配给|交给|发给/) else {
            return HomeTurnIntent(text, initial: initial)
        }
        let paired = app.devices.compactMap { row -> (id: UUID, name: String)? in
            guard (try? requirePairedDevice(row.id)) != nil, let name = homeOverviewDeviceName(row.id) else { return nil }
            return (row.id, name)
        }
        return HomeTurnIntent(text, initial: initial, devices: paired)
    }
}
