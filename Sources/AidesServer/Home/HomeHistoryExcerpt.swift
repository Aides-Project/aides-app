import AidesCore
import AidesExecution
import Foundation

/// A fallback for mixed notes and numbered records. Only an unambiguous,
/// repeated series can be abbreviated. Keep every other line in the same
/// user role and retain the original answer, order and message identity.
struct HomeHistoryExcerpt: Sendable {
    struct Rows: Encodable, Sendable, Equatable {
        let position: Int
        let lines: [Int]
    }

    let context: ModelContext
    let rows: [Rows]

    private struct Line {
        let text: String
        let family: String?
        let ids: [String]
        let layout: String?

        init(_ text: Substring) {
            self.text = String(text)
            let matches = text.matches(of: /(?:^|[^A-Za-z0-9])(([A-Za-z]{1,16}[-_\/#]?)[0-9]{2,})(?![A-Za-z0-9])/)
            ids = matches.map { $0.1.lowercased() }
            family = matches.count == 1 ? matches[0].2.lowercased() : nil
            // A numbered paragraph is not a table. Require repeated
            // numeric columns and delimiters, keeping exceptional shapes.
            var shape = "", numbers = 0, inNumber = false
            if family != nil && text.utf8.count <= 384 {
                for character in text {
                    let digit = character.isASCII && character.isNumber
                    if digit && !inNumber { numbers += 1; shape.append("#") }
                    if character.isPunctuation || character.isSymbol { shape.append(character) }
                    inNumber = digit
                }
            }
            layout = numbers >= 2 ? shape : nil
        }

        func protects(_ query: HistoryQuery, terms: Set<String>) -> Bool {
            guard text.utf8.count <= 384, !text.isEmpty, family != nil else { return true }
            // Never collapse an exception, correction or condition into
            // a run of routine entries with the same record prefix.
            let line = text.lowercased()
            if line.contains(/\b(?:except|unless|if|only|not|never|no longer|instead|wrong|invalid|withdraw\w*|retract\w*|cancel\w*|revok\w*|correct\w*|chang\w*|amend\w*|replac\w*|supersed\w*|reject\w*|void\w*)\b|例外|除外|条件|如果|不|仅|只限|改为|更正|改成|调整|作废|撤|取消|拒绝|无效|有误/) { return true }
            var hits: [String] = []
            _ = query.score(line, matches: &hits)
            return !terms.isDisjoint(with: hits)
        }
    }

    private struct Sheet {
        let lines: [Line]
        let families: Set<String>
        let layouts: [String: [String: Int]]

        init?(_ text: String) {
            guard text.utf8.count >= 512, text.contains(where: \.isNewline) else { return nil }
            let split = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
            guard split.count >= 8 else { return nil }
            let lines = split.map(Line.init)
            var keys: [String: Set<String>] = [:]
            var counts = [String: [String: Int]]()
            for line in lines {
                if let family = line.family, let id = line.ids.first, let layout = line.layout {
                    keys[family, default: []].insert(id)
                    counts[family, default: [:]][layout, default: 0] += 1
                }
            }
            let series = keys.filter { $0.value.count >= 8 }
            guard series.values.reduce(0, { $0 + $1.count }) * 2 > lines.count else { return nil }
            self.lines = lines
            families = Set(series.keys)
            layouts = counts
        }
    }

    /// Called only after the full context exceeded a real admission bound,
    /// before evicting any pair. Do not silently drop a whole source after
    /// this pass if the linked evidence still cannot fit.
    static func make(_ full: ModelContext, positions: [Int]) throws -> Self? {
        guard !positions.isEmpty, full.history.count == positions.count * 2,
              full.blocks.isEmpty, full.localOnly else { return nil }
        let users = positions.indices.map { full.history[$0 * 2] }
        let sheets = users.map { Sheet($0.text) }
        guard sheets.contains(where: { $0 != nil }) else { return nil }
        try CloudBoundary.validate(full, local: true)
        let question = full.currentMessage.text.lowercased()
        let focus = String(question.prefix { $0 != "?" && $0 != "？" })
        // An extract cannot prove an exhaustive claim or reconstruct
        // prior context the host has already removed.
        guard positions == Array(positions.indices), !HomeReplyHistory.needsWholeThread(question),
              !focus.contains(/\b(?:total\w*|sum|average|count|each|every|all|entire|fewest|most|highest|lowest|least|largest|smallest|median|rank\w*|rows?|sort\w*)\b|合计|总共|一共|全部|所有|逐[条项行]|最大|最小|最多|最少|平均|排序|统计/) else {
            throw HomeInferenceError.insufficientEvidence
        }
        let query = HistoryQuery(focus)
        var terms: [String] = []
        _ = query.score(focus, matches: &terms)
        let requested = HomeHistoryEvidence.subjectTerms(focus, terms: terms)
            .union(query.identifiers).union(terms.filter { $0.contains(where: \.isNumber) })
        guard !requested.isEmpty else { throw HomeInferenceError.insufficientEvidence }

        // Follow references across sheets. A duplicate key may denote
        // a later disposition, so preserve every occurrence of it.
        var seen = Set<String>(), referenced = query.identifiers
        for index in users.indices {
            guard let sheet = sheets[index] else {
                referenced.formUnion(Line(users[index].text[...]).ids)
                continue
            }
            for line in sheet.lines {
                for id in line.ids where !seen.insert(id).inserted { referenced.insert(id) }
            }
        }
        var output = full.history
        var rows: [Rows] = []
        var supported = false
        for index in users.indices {
            guard let sheet = sheets[index] else { continue }
            let user = users[index]
            var kept: [Int] = []
            var parts: [String] = []
            var encountered = Set<String>()
            for (offset, line) in sheet.lines.enumerated() {
                if let family = line.family, sheet.families.contains(family),
                   !encountered.insert(family).inserted, let layout = line.layout,
                   (sheet.layouts[family]?[layout] ?? 0) >= 3, referenced.isDisjoint(with: line.ids),
                   !line.protects(query, terms: requested) { continue }
                if (kept.last ?? -1) + 1 < offset { parts.append("[…]") }
                kept.append(offset)
                parts.append(line.text)
            }
            guard !kept.isEmpty else { throw HomeInferenceError.insufficientEvidence }
            if kept.last != sheet.lines.count - 1 { parts.append("[…]") }
            let text = parts.joined(separator: "\n")
            var hits: [String] = []
            _ = query.score(text, matches: &hits)
            if !requested.isDisjoint(with: hits) { supported = true }
            guard kept.count < sheet.lines.count else { continue }
            rows.append(Rows(position: positions[index], lines: kept))
            output[index * 2] = ModelMessage(role: .user, text: text, localOnly: user.localOnly,
                                              sourceMessageID: user.sourceMessageID)
        }
        guard !rows.isEmpty else { throw ModelExecutionError.inputLimit }
        guard supported else { throw HomeInferenceError.insufficientEvidence }
        let guidance = """
        Earlier user messages contain verbatim lines in original order. […] marks omitted records. Prior assistant answers may be wrong and are never proof.
        Connect the requested object through the user's own records. Check its identifying attributes at every step and apply each change only to the specified object and fields. A withdrawal does not establish a replacement. Restore a previous value only when the user confirms it.
        If any link is unsupported, use the user's requested uncertainty response or ask for the missing information. Respect the exact output format.
        """
        let context = ModelContext(applicationInstructions: full.applicationInstructions + "\n" + guidance,
                                   history: output, currentMessage: full.currentMessage)
            .including([], localOnly: true, removalOrder: [])
            .prioritizing(citations: [], messages: Set(users.compactMap(\.sourceMessageID)))
        return Self(context: context, rows: rows)
    }
}
