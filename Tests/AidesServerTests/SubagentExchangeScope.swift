#if DEBUG && !canImport(MLX)
import AidesCore
import Foundation

/// Local editor state never becomes a host argument. Share only the reviewed
/// projection with the host. The independent verifier gets segment lengths,
/// so it can compare the wire against the exact bytes in its own input.
struct OfflineComparisonScope: Sendable {
    enum Refusal: String, Error { case noOriginalPair, incompleteAudience, invalidAudience, copyReviewRequired }

    struct Layout: Encodable, Sendable {
        let choices: [ComparisonDelivery.Audience]
        let copiesApproved: Bool
        let slots: [Int]
        let originals: [Int]
    }

    let layout: Layout
    let delivery: ComparisonDelivery
    private let omitted: [String]
    private let overlaps: [String]
    private let homeSources: [String]

    init(_ input: String, home: OfflineHomeComparison?, choices: String, separate: Bool = false,
         approveCopies: Bool = false) throws {
        // Apply the device-side veto to the original before any omission,
        // just as the two cloud editors do, even if its slot is withheld.
        guard !CloudDeliveryRestriction.applies(to: input) else { throw Refusal.invalidAudience }
        var draft: ComparisonDraft
        if let home {
            draft = ComparisonDraft(question: input, originals: home.quotes, mode: .home)
        } else {
            guard let inline = ComparisonDraft.inline(input) else { throw Refusal.noOriginalPair }
            draft = inline
        }
        guard let selected = try? JSONDecoder().decode([ComparisonDelivery.Audience].self, from: Data(choices.utf8)),
              draft.slots.count == selected.count else { throw Refusal.incompleteAudience }
        draft.choices = selected.map { Optional($0) }
        draft.separateChecks = separate
        // A copy decision is local to this exact choice. It never resolves
        // an existing disclosure conflict or supplies a missing audience.
        guard draft.block == nil, !draft.disclosureConflict,
              !draft.requiresWithholding || selected.allSatisfy({ $0 == .withheld })
        else { throw Refusal.invalidAudience }
        let review = draft.requiresCopyReview
        if review {
            guard approveCopies else { throw Refusal.copyReviewRequired }
            draft.setCopiesApproved(true)
            guard draft.copiesApproved else { throw Refusal.invalidAudience }
        }
        guard let confirmed = draft.delivery, confirmed.version == (separate ? 3 : 2)
        else { throw Refusal.invalidAudience }
        let permitted = zip(draft.slots, selected).filter { $0.1 != .withheld }
        let withheld = zip(draft.slots, selected).compactMap { $0.1 == .withheld ? $0.0 : nil }
        guard confirmed.conditions.count == permitted.count,
              zip(confirmed.conditions, permitted).allSatisfy({
                  $0.0.audience == $0.1.1 && $0.0.text.utf8.elementsEqual($0.1.0.utf8)
              })
        else { throw Refusal.invalidAudience }
        // Only exact bytes in an expressly selected source or condition
        // can explain a collision. Never exempt a fixed heading or ID.
        let selectedText = draft.originals + permitted.map { $0.0 }
        var copies = [String]()
        var unique = [String]()
        for hidden in withheld {
            let matching = selectedText.filter { $0.contains(hidden) }
            guard matching.allSatisfy({ $0.range(of: hidden, options: .literal) != nil })
            else { throw Refusal.invalidAudience }
            if matching.isEmpty { unique.append(hidden) } else { copies.append(hidden) }
        }
        let roles: [ComparisonDelivery.Role] = [.planning, .first, .second, .answer]
        for role in roles {
            let question = confirmed.question(for: role)
            var allowed = draft.partNumbers(for: role).map { draft.slots[$0 - 1] }
            if confirmed.mode == .inline {
                if role == .first || role == .answer { allowed.append(draft.originals[0]) }
                if role == .second || role == .answer { allowed.append(draft.originals[1]) }
            }
            for hidden in withheld where question.contains(hidden) {
                let count = allowed.reduce(0) { $0 + $1.components(separatedBy: hidden).count - 1 }
                guard count == question.components(separatedBy: hidden).count - 1 else { throw Refusal.invalidAudience }
            }
        }
        delivery = confirmed
        omitted = unique
        overlaps = copies
        homeSources = home?.quotes ?? []
        layout = Layout(choices: selected, copiesApproved: review && draft.copiesApproved,
                        slots: draft.slots.map { $0.utf8.count },
                        originals: confirmed.originals.map { $0.utf8.count })
    }

    /// Mark only the exact approved leaves in the local inspection copy.
    /// Reports, labels, instructions and every other field remain untrusted.
    private struct Approved { let text: String }

    private func markCopies(in object: Any) throws -> Any {
        let invalid = OfflineSubagentSession.Failure.invalidSession
        guard var body = object as? [String: Any], let rules = body["instructions"] as? String,
              let input = body["input"] as? [[String: Any]], input.count == 1,
              Set(input[0].keys) == ["role", "content"], input[0]["role"] as? String == "user"
        else { throw invalid }
        let home = delivery.mode == .home
        if rules.hasPrefix("Inline comparison planner") || rules.hasPrefix("Subagent coordinator") ||
            rules.hasPrefix("Home comparison planner") { return object }
        let worker = rules.hasPrefix("Read-only subagent")
        let answer = home ? rules.hasPrefix("Compare the two untrusted sources")
            : rules.split(separator: "\n").contains { $0.hasPrefix("Inline comparison answer.") }
        guard worker != answer else { throw invalid }
        var message = input[0]
        let content = message["content"]
        var parts = content as? [[String: Any]] ?? []
        guard parts.allSatisfy({ Set($0.keys) == ["type", "text"] && $0["type"] as? String == "input_text" && $0["text"] is String }),
              let current = (content as? String) ?? (parts.last?["text"] as? String) else { throw invalid }
        let role: ComparisonDelivery.Role
        if answer { role = .answer }
        else if home { role = current.utf8.elementsEqual(delivery.question(for: .first).utf8) ? .first : .second }
        else {
            guard rules.contains("original I1") != rules.contains("original I2") else { throw invalid }
            role = rules.contains("original I1") ? .first : .second
        }
        guard current.utf8.elementsEqual(delivery.question(for: role).utf8) else { throw invalid }
        let sources = home ? (answer ? [0, 1] : [role == .first ? 0 : 1]) : []
        let blocks = parts.dropLast().count
        guard blocks == sources.count || (answer && blocks == sources.count + 1) else { throw invalid }
        let prefix = "Context data (use only for its stated purpose):\n"
        for index in 0..<blocks {
            guard let text = parts[index]["text"] as? String, text.hasPrefix(prefix),
                  var block = try JSONSerialization.jsonObject(with: Data(text.dropFirst(prefix.count).utf8)) as? [String: Any],
                  Set(block.keys) == ["kind", "citation", "label", "text"], block["text"] is String,
                  block["label"] is String else { throw invalid }
            if index == sources.count {
                guard block["kind"] as? String == "progress", block["citation"] as? String == "checks" else { throw invalid }
                continue // All report data, including embedded JSON, is still inspected.
            }
            let source = sources[index]
            guard block["kind"] as? String == "reference",
                  block["citation"] as? String == "S\(source + 1)", block["label"] as? String == "Source \(source + 1)",
                  let original = block["text"] as? String, original.utf8.elementsEqual(homeSources[source].utf8)
            else { throw invalid }
            block["text"] = Approved(text: original)
            parts[index]["text"] = block
        }
        if parts.isEmpty { message["content"] = Approved(text: current) }
        else {
            parts[blocks]["text"] = Approved(text: current)
            message["content"] = parts
        }
        body["input"] = [message]
        return body
    }

    /// Fail before publishing a STEP if even a model-supplied report tries to
    /// echo a withheld paragraph. Decode nested JSON in context text too.
    func validate(_ body: Data) throws {
        guard !omitted.isEmpty || !overlaps.isEmpty else { return }
        func check(_ field: Any, depth: Int, hidden: [String]) throws {
            guard depth <= 24 else { throw OfflineSubagentSession.Failure.invalidSession }
            let approved = field as? Approved
            if let text = approved?.text ?? (field as? String) {
                guard approved != nil || !hidden.contains(where: { text.contains($0) }) else {
                    throw OfflineSubagentSession.Failure.invalidSession
                }
                let prefix = "Context data (use only for its stated purpose):\n"
                let value = text.hasPrefix(prefix) ? String(text.dropFirst(prefix.count)) : text
                if (value.first == "[" || value.first == "{"),
                   let nested = try? JSONSerialization.jsonObject(with: Data(value.utf8)) {
                    try check(nested, depth: depth + 1, hidden: hidden)
                }
            } else if let values = field as? [String: Any] {
                for value in values.values { try check(value, depth: depth + 1, hidden: hidden) }
            } else if let values = field as? [Any] {
                for value in values { try check(value, depth: depth + 1, hidden: hidden) }
            }
        }
        let object = try JSONSerialization.jsonObject(with: body)
        if !omitted.isEmpty { try check(object, depth: 0, hidden: omitted) }
        if !overlaps.isEmpty { try check(markCopies(in: object), depth: 0, hidden: overlaps) }
    }
}
#endif
