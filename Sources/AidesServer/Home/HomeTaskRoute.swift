import AidesCore
import Foundation

/// A read-only inventory with two explicitly governed device operands.
/// Keep occurrences separate, even if both refer to the same device.
/// Unknown modifiers belong to the ordinary parser, never a looser search.
struct HomeTaskRoute {
    typealias Device = (id: UUID, name: String)
    let origin: String
    let target: UUID
    let predicate: String

    init?(_ text: String, devices: [Device]) {
        guard text.utf8.count <= 1024, text.contains(/\b(?:tasks?|jobs?)\b|任务/),
              text.contains(/\b(?:from|submitted|both)\b|从|由|提交|交给/),
              !text.contains(/["“”「」《》\n;；]/) else { return nil }

        var bindings: [(Range<String.Index>, Device)] = []
        for device in devices {
            let alias = device.name.lowercased()
            guard !alias.isEmpty else { continue }
            for range in text.ranges(of: alias) {
                func attached(_ c: Character?) -> Bool {
                    guard let c else { return false }
                    return c.isASCII && (c.isLetter || c.isNumber || "-_".contains(c))
                }
                guard !attached(text[..<range.lowerBound].last), !attached(text[range.upperBound...].first) else { continue }
                bindings.append((range, device))
                if bindings.count > 2 { return nil }
            }
        }
        bindings.sort { $0.0.lowerBound < $1.0.lowerBound }
        guard let (first, sender) = bindings.first else { return nil }
        var prefix = text[..<first.lowerBound].trimmingCharacters(in: .whitespaces)
        var suffix: String
        if bindings.count == 1 {
            let tail = text[first.upperBound...].trimmingCharacters(in: .whitespaces)
            if let reflexive = tail.prefixMatch(of: /^(?:submitted|sent) to itself\b/) {
                suffix = String(tail[reflexive.range.upperBound...])
            } else if let pair = tail.prefixMatch(of: /^as both (?:the )?(.+?) and (?:the )?(.+?)$/),
                      let a = HomeListIntent.roleName(String(pair.1)),
                      let b = HomeListIntent.roleName(String(pair.2)),
                      (a == .origin && b == .target) || (a == .target && b == .origin) {
                // An explicit shared subject binds both roles. A single
                // occurrence with one ungoverned role cannot fill the other.
                prefix = prefix.replacing(/\bwith$/, with: "")
                suffix = ""
            } else { return nil }
            target = sender.id
        } else {
            let (last, receiver) = bindings[1]
            guard first.upperBound < last.lowerBound else { return nil }
            let relation = text[first.upperBound..<last.lowerBound].trimmingCharacters(in: .whitespaces)
            suffix = text[last.upperBound...].trimmingCharacters(in: .whitespaces)
            if let cue = prefix.firstMatch(of: /\b(?:(?:sent|submitted) (?:from|on)|from)$/) {
                // A plain "to" needs an actual transfer verb.
                let link = relation.replacing(/^(?:and\s+|,\s*)/, with: "")
                if link == "for", cue.output != "from",
                   let verb = suffix.prefixMatch(of: /^to (?:run|execute)\b/) {
                    suffix.removeSubrange(verb.range)
                } else if link.wholeMatch(of: /(?:assigned to|to run on|for execution on)/) == nil &&
                    (link != "to" || cue.output == "from") { return nil }
                prefix.removeSubrange(cue.range)
            } else if let cue = prefix.firstMatch(of: /(?:从|由|我用|我在)$/) {
                let link = relation.replacing(/[\s、,，]/, with: "")
                guard link.wholeMatch(of: /上?(?:(?:发起|提交|发出)(?:并|也)?(?:指定)?(?:在|交给|分配给|指派给|给|到)|交给|发给)/) != nil else { return nil }
                if let action = suffix.prefixMatch(of: /^上?(?:执行|跑|做|处理)(?=的|[，、,]|$)/) {
                    suffix.removeSubrange(action.range)
                } else if link.hasSuffix("在") { return nil }
                prefix.removeSubrange(cue.range)
            } else { return nil }
            target = receiver.id
        }
        origin = HomeOverviewQuery.key(sender.name)
        let inventory = (prefix + " " + suffix)
            .replacing(/(?:没能?|未能)(?:做|办|跑|执行)成功/, with: "失败")
            .replacing("排着队", with: "排队")
        // The rest must be a single status plus a list/count request.
        // Never drop a timeframe, label, exception or question about delivery.
        let states = HomeWorkspaceLanguage(inventory).states
        guard states.count == 1, let state = states.first,
              [.queued, .failed, .completed].contains(state) else { return nil }
        let residue = inventory
            .replacing(/\b(?:please|find|show|list|me|i|need|the|which|what|that|are|was|were|have|has|still|jobs?|tasks?|for|queue|queued|failed|completed|how many|count)\b/, with: " ")
            .replacing(/帮我|我想看|请|列一下|列出|找找|看看|任务|哪些|结果|排队|队列|失败|已完成|多少|几条|几项|[中的里还有在了正]/, with: " ")
            .trimmingCharacters(in: .whitespaces.union(.init(charactersIn: "、,，")))
        guard residue.isEmpty else { return nil }
        let count = inventory.contains(/\b(?:how many|count)\b|多少|几条|几项/)
        predicate = (count ? "how many " : "list ") + state.rawValue + " tasks"
    }
}
