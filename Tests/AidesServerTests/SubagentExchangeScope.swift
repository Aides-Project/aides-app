#if DEBUG && !canImport(MLX)
import AidesCore
import Foundation

/// Local editor state never becomes a host argument. Share only the reviewed
/// projection with the host. The independent verifier gets segment lengths,
/// so it can compare the wire against the exact bytes in its own input.
struct OfflineComparisonScope: Sendable {
    enum Refusal: String, Error { case noOriginalPair, incompleteAudience, invalidAudience }

    struct Layout: Encodable, Sendable {
        let choices: [ComparisonDelivery.Audience]
        let slots: [Int]
        let originals: [Int]
    }

    let layout: Layout
    let delivery: ComparisonDelivery
    private let omitted: [String]

    init(_ input: String, home: OfflineHomeComparison?, choices: String, separate: Bool = false) throws {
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
        guard let confirmed = draft.delivery, confirmed.version == (separate ? 3 : 2)
        else { throw Refusal.invalidAudience }
        let permitted = zip(draft.slots, selected).filter { $0.1 != .withheld }
        let withheld = zip(draft.slots, selected).compactMap { $0.1 == .withheld ? $0.0 : nil }
        let roles: [ComparisonDelivery.Role] = [.planning, .first, .second, .answer]
        let prompts = roles.map { confirmed.question(for: $0) } + draft.originals
        guard confirmed.conditions.count == permitted.count,
              zip(confirmed.conditions, permitted).allSatisfy({
                  $0.0.audience == $0.1.1 && $0.0.text.utf8.elementsEqual($0.1.0.utf8)
              }),
              withheld.allSatisfy({ hidden in !prompts.contains { $0.contains(hidden) } })
        else { throw Refusal.invalidAudience }
        delivery = confirmed
        omitted = withheld
        layout = Layout(choices: selected, slots: draft.slots.map { $0.utf8.count },
                        originals: confirmed.originals.map { $0.utf8.count })
    }

    /// Fail before publishing a STEP if even a model-supplied report tries to
    /// echo a withheld paragraph. Decode nested JSON in context text too.
    func validate(_ body: Data) throws {
        guard !omitted.isEmpty else { return }
        func check(_ field: Any, depth: Int) throws {
            guard depth <= 24 else { throw OfflineSubagentSession.Failure.invalidSession }
            if let text = field as? String {
                guard !omitted.contains(where: { text.contains($0) }) else {
                    throw OfflineSubagentSession.Failure.invalidSession
                }
                let prefix = "Context data (use only for its stated purpose):\n"
                let value = text.hasPrefix(prefix) ? String(text.dropFirst(prefix.count)) : text
                if (value.first == "[" || value.first == "{"),
                   let nested = try? JSONSerialization.jsonObject(with: Data(value.utf8)) {
                    try check(nested, depth: depth + 1)
                }
            } else if let values = field as? [String: Any] {
                for value in values.values { try check(value, depth: depth + 1) }
            } else if let values = field as? [Any] {
                for value in values { try check(value, depth: depth + 1) }
            }
        }
        try check(JSONSerialization.jsonObject(with: body), depth: 0)
    }
}
#endif
