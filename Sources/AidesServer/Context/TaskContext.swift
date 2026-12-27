import AidesCore
import Foundation

/// A bounded view of original lines. Never synthesize a value, authorize
/// an operation, or infer a completed action from a conversation.
struct TaskContext {
    static let limit = 128
    static let budget = 3072
    struct Quote {
        let original: Message
        let text: String
        let score: Int
    }
    var quotes = [Quote]()
    var replaceSearch = false
    var clarify = false

    private enum Line {
        case boundary, rule, choice, field(String), correction(String)
    }

    private static func matches(_ text: String, _ expression: String) -> Bool {
        text.range(of: expression, options: [.regularExpression, .caseInsensitive]) != nil
    }

    private static func endsScope(_ text: String) -> Bool {
        matches(text, #"^\s*(?:请)?(?:换个?话题|换题|取消|撤回|结束任务|任务已完成|不做了|新任务|(?:cancel|revoke|new (?:task|topic)|switch to|task complete)\b)"#)
    }

    private static func choice(_ text: String) -> Bool {
        matches(text, #"第[一二三四五六七八九十\d]+[个项款种条套]|\b(?:first|second|third|option (?:one|two|\d+))\b"#)
    }

    private static func lines(_ text: String) -> [(Line, String)] {
        guard text.utf8.count <= 8192,
              !matches(text, #"^(?:引用|引文|原文|摘录|转发|检查清单|原来|曾经|据说|[>“「『"]|(?:quote|example|checklist|originally|previously|imported)\b)|\x60{3}"#)
        else { return [] }
        var result = [(Line, String)]()
        for raw in text.split(whereSeparator: \.isNewline).prefix(96) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, !line.contains("?"), !line.contains("？"),
                  !matches(line, #"^[-*>“「『"]|原来是|原本是|\b(?:used to be|originally)\b"#) else { continue }
            let parts = line.split(maxSplits: 1, omittingEmptySubsequences: false, whereSeparator: { $0 == ":" || $0 == "：" })
            let key = parts[0].trimmingCharacters(in: .whitespaces).lowercased()
            let labeled = parts.count == 2 && !parts[1].isEmpty
            if labeled && ["任务","目标","对象","账户","账号","task","goal","account","object"].contains(key) {
                result.append((.boundary, line))
            } else if labeled && ["限制","约束","禁止","范围","要求","待办","待定","constraint","constraints","scope","pending","requirements"].contains(key) {
                result.append((.rule, line))
            } else if labeled && ["选择","决定","选定","choice","decision"].contains(key) ||
                        matches(line, #"^(?:就)?(?:按|采用|选用?|使用|choose |use |take )"#) && choice(line) {
                result.append((.choice, line))
            } else {
                let edit = labeled && ["更正","更新","修改","correction","update"].contains(key)
                let value = edit ? parts[1].trimmingCharacters(in: .whitespaces) : line
                let normalized = value.lowercased().replacingOccurrences(of: #"^(?:change |set |把|将)"#, with: "", options: .regularExpression)
                if let separator = normalized.range(of: #"改为|改成|调整为| (?:to|is now) "#, options: .regularExpression),
                   edit || matches(value, #"改为|改成|调整为|^(?:change|set)\b"#) {
                    let field = normalized[..<separator.lowerBound].trimmingCharacters(in: .whitespaces)
                    if !field.isEmpty && field.count <= 28 { result.append((.correction(field), line)) }
                } else if labeled && key.count <= 28 && key.allSatisfy({ $0.isLetter || $0.isNumber || $0 == " " }) {
                    result.append((.field(key), line))
                }
            }
        }
        return result
    }

    /// A missing exchange breaks adjacency. Only the contiguous checked
    /// local suffix may contribute a choice or an update.
    static func select(_ question: String, turns: ArraySlice<[Message]>, recent: Set<UUID>,
                       hits: Set<UUID>, gap: Bool) -> Self {
        var result = Self()
        guard question.utf8.count <= 2048 else { return result }
        let query = question.trimmingCharacters(in: .whitespacesAndNewlines)
        if matches(query, #"回看|最初|原来|当时|历史|\b(?:original|originally|previously|look back|history)\b"#) { return result }
        if gap && choice(query) {
            return Self(replaceSearch: true, clarify: true)
        }
        guard !turns.isEmpty, turns.count * 2 > recent.count || !hits.isEmpty else { return result }
        let current = lines(query)
        if endsScope(query) || current.contains(where: { if case .boundary = $0.0 { true } else { false } }) {
            return Self(replaceSearch: true)
        }
        let continuing = matches(query, #"^(?:请)?(?:继续|接着|往下|下一步|剩下的|更正|其他不变|(?:continue|go on|next step|keep the rest|correction)\b)"#)
        let edits = current.compactMap { kind, _ -> String? in
            if case let .correction(key) = kind { return key }
            return nil
        }
        guard continuing || !edits.isEmpty || !hits.isEmpty else { return result }
        var changed = Set(edits)
        var remaining = budget
        var anchored = false
        var relevant = continuing || !edits.isEmpty
        var picked = false
        var fields = Set<String>()
        func include(_ message: Message, _ text: String, _ score: Int) {
            guard !recent.contains(message.id), !text.isEmpty, text.utf8.count <= remaining,
                  result.quotes.count < 6 else { return }
            remaining -= text.utf8.count
            result.quotes.append(Quote(original: message, text: text, score: score))
        }
        let window = turns.suffix(limit)
        for i in window.indices.reversed() {
            let user = window[i][0]
            guard user.text.utf8.count <= 8192 else { break }
            if endsScope(user.text) {
                result.replaceSearch = true
                break
            }
            let entries = lines(user.text)
            guard !entries.isEmpty else { continue }
            var kept = [String]()
            var stop = false
            var score = 6
            var needsDefinition = false
            for (kind, line) in entries.reversed() {
                switch kind {
                case .boundary: anchored = true; stop = true
                case .rule: anchored = true
                case .choice:
                    guard !picked else { continue }
                    picked = true
                    needsDefinition = choice(line)
                    anchored = true
                    score = 9
                case .field(let key):
                    guard !changed.contains(key), fields.insert(key).inserted else { continue }
                case .correction(let key):
                    guard changed.insert(key).inserted else { continue }
                    score = 10
                }
                kept.append(line)
            }
            relevant = relevant || hits.contains(user.id)
            include(user, kept.reversed().joined(separator: "\n"), score)
            if needsDefinition, i > window.startIndex {
                let previous = window[i - 1]
                for message in previous where message.text.utf8.count <= 1024 && choice(message.text) {
                    include(message, message.text, 8)
                    break
                }
            }
            if stop { break }
        }
        guard anchored && relevant else { return Self(replaceSearch: result.replaceSearch) }
        result.replaceSearch = true
        result.quotes.reverse()
        return result
    }
}
