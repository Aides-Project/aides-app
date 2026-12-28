import AidesCore
import Foundation

extension HomeWorkspaceLanguage {
    /// Keep selection separate from requests about how to present the
    /// result. Strip a clause only when all its words are accounted for.
    /// A title, device name, negation or extra filter must survive.
    static func selection(_ original: String) -> String {
        let question = HomeWorkspaceLanguage(original)
        guard !question.words.isDisjoint(with: ["tasks", "jobs", "work", "workspace"]) ||
                !question.states.isEmpty else { return original }
        guard original.unicodeScalars.allSatisfy({ $0.isASCII || $0 == "’" || $0 == "‑" }) else { return original }
        var line = original.replacingOccurrences(of: "’", with: "'")
        func remove(_ pattern: String, replacing: String = " ") {
            line = line.replacingOccurrences(of: pattern, with: replacing, options: .regularExpression)
        }
        // In an inverted question the speaker is the initiating actor.
        // An assigned target alone cannot prove the device of origin.
        remove(#"\b(?:(?:did|do) (?:i|we) (?:start|launch|initiate|submit|create|send)|(?:have |had )?(?:i|we) (?:started|launched|initiated|submitted|created|sent))\s+(?:on|from|using)\b"#,
               replacing: " initiated from ")
        // Coordinated past-tense predicates share the auxiliary.
        if question.words.contains("did") {
            remove(#"\bfinish\b"#, replacing: " finished ")
            remove(#"\bfail\b"#, replacing: " failed ")
        }
        remove(#"\b(finished|completed)\s+successfully\b"#, replacing: "$1")
        // A passive perfect such as "we've finished" is a predicate,
        // not an implicit title or the name of a device.
        remove(#"\b(?:we|they|i|you)(?:'ve| have| had)?\s+(?=(?:already )?(?:completed?|finished|done|queued|cancelled)\b)"#)
        remove(#"\b(?:are|were|is|was|did|have been)\s+(?:already |now )?complete\b"#, replacing: " completed ")
        remove(#"\b(?:did\s+)?(?:we|they|i|you|them)\s+complete\b"#, replacing: " completed ")
        remove(#"\b(?:page by page|one page at a time|(?:starting |beginning )(?:with |from )(?:the )?most recent(?: first)?)\b"#)
        remove(#"\btasks'\s+"#, replacing: " tasks ")
        let predicate = HomeWorkspaceLanguage(String(original.prefix { !"?!.;".contains($0) }))
        if !predicate.checksReplies {
            remove(#"\bgot (?:a |their )?repl(?:y|ies)\b"#, replacing: " completed ")
        }
        let parts = line.split(whereSeparator: { "?!;.".contains($0) })
        if parts.count > 1, let primary = parts.first {
            let first = HomeWorkspaceLanguage(String(primary))
            let rest = parts.dropFirst().joined(separator: " ")
            let tail = HomeWorkspaceLanguage(rest)
            if first.words.contains("else"), !first.states.isEmpty, tail.workspace, tail.states.isEmpty, tail.words.contains("all") {
                // "What else is there? Show all tasks" explicitly opens
                // the scope. Do not import a status from the aside.
                line = rest
            } else if !first.states.isEmpty || first.workspace {
                let layout = presentationTokens.union(["list", "all", "of", "them", "it", "me", "the",
                    "as", "well", "see", "could", "i", "would", "please", "show", "give", "to", "start",
                    "with", "first", "page", "current", "this", "on", "for", "each", "a", "answer", "its",
                    "these", "those", "tasks", "results", "d", "like", "full", "want", "complete"])
                if !tail.words.contains("first") || tail.words.contains("page") {
                    if tail.words.isSubset(of: layout) && !tail.words.isDisjoint(with: presentationTokens.union(["list", "page", "all", "show"])) {
                        line = String(primary)
                    }
                }
            }
        }
        // Moving an attribution request to the end does not turn "who"
        // into an origin predicate. Every task line already gives origin.
        remove(#"[, ]+(?:and )?(?:who (?:started|submitted|initiated) them|(?:and )?(?:the )?devices? they came from)\s*$"#)
        remove(#"[, ]+(?:with|and|including|showing) (?:their |its |the )?(?:titles?|names?|status(?:es)?|origins?|devices?)(?: and (?:titles?|names?|status(?:es)?|origins?|devices?))*\s*$"#)
        remove(#"[, ]+(?:with|and|including|showing) (?:their |its |the )?devices? (?:that|which) (?:initiated|submitted|started|created) (?:them|each one|each task)\s*$"#)
        // A format suggestion is not a request to use a stale page.
        remove(#"\b(?:start|begin)(?:ning|ing)? (?:with|on) (?:the )?first page\s*$"#)
        return line.trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
    }

    /// Only the first, explicitly plural, status-qualified inventory
    /// may introduce its own list. Later references need the private
    /// conversation's actual anchor. Never infer a subject from "them".
    var initialInventory: String? {
        guard !states.isEmpty, !words.isDisjoint(with: ["tasks", "jobs"]),
              !refersToObject, !wantsComparison, !asksAboutRetry, !unsupportedFilter,
              words.isDisjoint(with: ["previous", "earlier", "prior", "above", "same", "compare",
                                      "draft", "write", "send", "approve", "cancel", "retry", "remaining"]),
              !words.isDisjoint(with: ["list", "which", "show", "what", "many", "all", "every"]) else { return nil }
        var value = text
        for pattern in [#"\b(?:these|those)\b"#,
                        #"\b(?:in|on|from) (?:this|the current) (?:list|page)\b"#,
                        #"\b(?:this|the current) (?:list|page)\b"#] {
            value = value.replacingOccurrences(of: pattern, with: " ", options: .regularExpression)
        }
        guard value != text else { return nil }
        return value
    }

    private static let presentationTokens: Set<String> = [
        "titles", "title", "name", "names", "status", "statuses", "total", "totals", "origin", "origins",
        "item", "items", "and"
    ]
}
