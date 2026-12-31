import AidesCore
import Foundation
import SwiftUI

extension ComparisonDraft {
    var allPartsShared: Bool { !choices.isEmpty && choices.allSatisfy { $0 == .checksAndMain } }

    var reviewedSummary: String {
        let copies = otherCopies
        guard let first = copies.first else { return countSummary }
        let notice = copies.count == 1 && first.originals.count + first.sent.count <= 3
            ? copyNotice(first)
            : L10n.text("Other copies of local text will also be sent. Check each part.")
        return notice + "\n" + countSummary
    }

    func copyNotice(_ copy: OtherCopies) -> String {
        let prefix = mode == .home ? "S" : "I"
        let originals = copy.originals.map { prefix + String($0) }
        let parts = copy.sent.map(String.init)
        let locations = (originals + parts.map { L10n.text("part \($0)") }).joined(separator: L10n.text(", ", id: "list.separator"))
        if originals.count == 1, parts.isEmpty {
            return L10n.text("Part \(copy.local)’s text will be sent with \(locations). This copy stays on this Mac.")
        }
        return L10n.text("Part \(copy.local)’s text also goes with \(locations). This copy stays on this Mac.")
    }

    private var countSummary: String {
        if allPartsShared {
            if choices.count == 1 {
                return separateChecks ? L10n.text("The main model and both assistants get this part. Change recipients to limit access.") : L10n.text("The main model and any assigned assistant get this part. Change recipients to limit access.")
            }
            let count = choices.count
            let who = separateChecks ? L10n.text("The main model and both assistants receive all \(count) extra parts.") : L10n.text("The main model receives all \(count) extra parts. If assigned, each assistant does too.")
            return who + L10n.text(" To limit who sees a part, change its recipients. Text alone can’t do this.")
        }
        let kept = choices.filter { $0 == .withheld }.count
        let sent = choices.count - kept
        if sent == 0 {
            if kept == 0 { return L10n.text("Both originals only.") }
            return L10n.plural("comparison.onlyOriginals", count: kept)
        }
        if kept == 0 { return L10n.plural("comparison.originalsWithParts", count: sent) }
        let amount = L10n.plural("comparison.originalsAndParts", count: sent)
        let local = L10n.plural("comparison.localParts", count: kept)
        return L10n.text("\(amount) \(local)", id: "comparison.sharedAndKept")
    }
}

/// The draft stays in the editor. Only the reviewed delivery may supply
/// model-facing text to a preview, including when the model works alone.
struct ComparisonScopeEditor: View {
    @Binding var draft: ComparisonDraft
    var supportsSeparateChecks = false
    @ViewState private var expanded = false

    private typealias Audience = ComparisonDelivery.Audience

    var body: some View {
        let shown = draft
        let prefix = shown.mode == .home ? "S" : "I"
        VStack(alignment: .leading, spacing: 10) {
            if supportsSeparateChecks {
                heading(L10n.text("Check method"))
                DesktopPicker(L10n.text("Check method"), selection: Binding(
                    get: { shown.separateChecks },
                    set: { next in
                        guard current(shown), supportsSeparateChecks else { return }
                        draft.separateChecks = next
                    }), options: [
                        .init(false, L10n.text("Let the model decide")),
                        .init(true, L10n.text("Check each message separately"))
                    ], showsLabel: false)
                    .accessibilityIdentifier("comparison-check-method")
            }
            scope(prefix)
            if shown.slots.count == shown.choices.count {
                if !shown.slots.isEmpty {
                    Divider()
                    assignments(shown, prefix: prefix)
                        // Dismantle a pending picker if the text or order changes.
                        .id(([shown.question] + shown.originals).map { Data($0.utf8) })
                }
                if let delivery = shown.previewDelivery {
                    if shown.allPartsShared && shown.mode == .home {
                        explanation(shown.reviewedSummary)
                    } else if !shown.allPartsShared && !delivery.conditions.isEmpty {
                        destinations(shown, prefix: prefix)
                    }
                    if shown.requiresCopyReview {
                        ComparisonCopyReview(draft: $draft, shown: shown)
                    }
                    DisclosureGroup(isExpanded: $expanded) {
                        if expanded {
                            ComparisonScopePreview(delivery: delivery, originals: shown.originals)
                                .padding(.top, 6)
                        }
                    } label: {
                        Text(verbatim: L10n.text("Preview each step"))
                            .desktopUIFont(.body, weight: .medium)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .accessibilityIdentifier("comparison-scope-disclosure")
                } else if shown.choices.contains(nil) {
                    explanation(L10n.text("Choose who gets each unassigned part or keep it in the local draft."))
                        .accessibilityIdentifier("comparison-scope-incomplete")
                } else {
                    unavailable
                }
            } else {
                unavailable
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .lineLimit(nil)
        .privacySensitive()
        .onChange(of: draft.question) { _, _ in expanded = false }
        .onChange(of: draft.originals) { _, _ in expanded = false }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("comparison-scope-editor")
    }

    private func scope(_ prefix: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            heading(L10n.text("Who gets the originals?"))
            if draft.separateChecks {
                explanation(L10n.text("Planning is skipped. Each original gets one subtask. The main model compares both."))
            } else {
                explanation(L10n.text("The model decides whether to split the work using only the type of check and the source numbers. It cannot see your originals or criteria at that step."))
            }
            regularScope(prefix)
        }
    }

    @ViewBuilder private func regularScope(_ prefix: String) -> some View {
        explanation(draft.separateChecks ? L10n.text("The \(prefix)1 and \(prefix)2 assistants each get their own original and the parts you select for them. They can’t see each other’s work.") : L10n.text("If assigned, the \(prefix)1 and \(prefix)2 assistants each get their own original and the parts you select for them. They can’t see each other’s work."))
        explanation(L10n.text("The main model always gets both originals and every part you send, plus any reports with verified quotes."))
    }

    private func heading(_ text: String) -> some View {
        Text(verbatim: text)
            .desktopUIFont(.body, weight: .semibold)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityAddTraits(.isHeader)
    }

    private func assignments(_ shown: ComparisonDraft, prefix: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            heading(L10n.text("Choose recipients for each part"))
            explanation(L10n.text("Only your choices set the recipients. Instructions in one part won’t change who gets another."))
            Text(verbatim: summary(shown.choices))
                .desktopUIFont(.body, weight: .medium)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("comparison-scope-summary")
            if shown.choices.allSatisfy({ $0 == nil }) {
                explanation(L10n.text("Both assistants and the main model receive shared criteria."))
                SettingsActions {
                    Button {
                        if current(shown) { draft.shareAll() }
                    } label: {
                        action(L10n.text("Use all as shared criteria"))
                    }
                    .accessibilityIdentifier("comparison-scope-share-all")
                    Button {
                        if current(shown) { draft.withholdAll() }
                    } label: {
                        action(L10n.text("Check originals only, keep all criteria on this Mac"))
                    }
                    .accessibilityIdentifier("comparison-scope-originals")
                }
            } else {
                SettingsActions {
                    Button {
                        guard current(shown) else { return }
                        expanded = false
                        draft.choices = Array(repeating: nil, count: shown.choices.count)
                    } label: {
                        action(L10n.text("Reset all choices"))
                    }
                    .accessibilityIdentifier("comparison-scope-reset")
                }
                explanation(L10n.text("Change any part below. Reset all choices to use a bulk option."))
            }
            let copies = shown.otherCopies
            ForEach(shown.slots.indices, id: \.self) { index in
                Divider()
                slot(index, in: shown, prefix: prefix)
                if let copy = copies.first(where: { $0.local == index + 1 }) {
                    Text(verbatim: shown.copyNotice(copy))
                        .desktopUIFont(.callout, weight: .medium)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("comparison-copy-\(index + 1)")
                }
            }
        }
    }

    private func action(_ title: String) -> some View {
        Text(verbatim: title)
            .desktopUIFont(.body)
            .fixedSize(horizontal: false, vertical: true)
            .multilineTextAlignment(.leading)
            .padding(.vertical, 4)
    }

    private func destinations(_ shown: ComparisonDraft, prefix: String) -> some View {
        let optional = shown.separateChecks ? "" : L10n.text(" (if assigned)")
        return VStack(alignment: .leading, spacing: 6) {
            Divider()
            heading(L10n.text("Who gets each part"))
            if !shown.otherCopies.isEmpty {
                explanation(L10n.text("A local choice applies to this copy. Other copies follow their own recipients."))
            } else if shown.hasWithheld {
                explanation(L10n.text("The model won’t see parts kept on this Mac or the instructions in them. Check that each step has what it needs."))
            } else {
                explanation(L10n.text("The main model also receives each part sent to an assistant. Check the recipients for each part."))
            }
            destination(L10n.text("\(prefix)1 assistant") + optional, shown.partNumbers(for: .first))
            destination(L10n.text("\(prefix)2 assistant") + optional, shown.partNumbers(for: .second))
            destination(L10n.text("Main answer"), shown.partNumbers(for: .answer))
            if shown.hasWithheld {
                destination(L10n.text("On this Mac only"), shown.partNumbers(for: nil))
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("comparison-scope-destinations")
    }

    private func destination(_ name: String, _ numbers: [Int]) -> some View {
        let parts = numbers.map(String.init)
        let label = numbers.isEmpty ? L10n.text("Its original only") : (numbers.count == 1 ? L10n.text("Part \(parts[0])") : L10n.text("Parts \(parts.joined(separator: L10n.text(", ", id: "list.separator")))"))
        return Text(verbatim: L10n.text("\(name) — \(label)", id: "comparison.destinations"))
            .desktopUIFont(.callout, weight: .medium)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func summary(_ choices: [Audience?]) -> String {
        let total = choices.count
        let pending = choices.filter { $0 == nil }.count
        let local = choices.filter { $0 == .withheld }.count
        let sent = total - pending - local
        if pending > 0 {
            return L10n.plural("comparison.undecided", count: total, values: [pending.formatted(.number.locale(L10n.locale))])
        }
        return L10n.plural("comparison.destinationsSummary", count: total, values: [sent.formatted(.number.locale(L10n.locale)), local.formatted(.number.locale(L10n.locale))])
    }

    // A menu callback can outlive the question or source order that opened
    // it. Never move a choice to replacement text at the same index.
    private func current(_ snapshot: ComparisonDraft) -> Bool {
        draft.copyRevision == snapshot.copyRevision && draft.copiesApproved == snapshot.copiesApproved &&
            draft.mode == snapshot.mode && draft.separateChecks == snapshot.separateChecks && draft.choices == snapshot.choices &&
            draft.question.utf8.elementsEqual(snapshot.question.utf8) &&
            draft.originals.elementsEqual(snapshot.originals, by: { $0.utf8.elementsEqual($1.utf8) }) &&
            draft.slots.elementsEqual(snapshot.slots, by: { $0.utf8.elementsEqual($1.utf8) })
    }

    private func slot(_ index: Int, in snapshot: ComparisonDraft, prefix: String) -> some View {
        let number = index + 1
        let selection = Binding<Audience?>(get: {
            snapshot.choices[index]
        }, set: { next in
            guard current(snapshot) else { return }
            draft.choices[index] = next
        })
        let options: [DesktopOption<Audience?>] = [
            .init(.firstAndMain, L10n.text("\(prefix)1 assistant and main")),
            .init(.secondAndMain, L10n.text("\(prefix)2 assistant and main")),
            .init(.main, L10n.text("Main only")),
            .init(.checksAndMain, L10n.text("Both assistants and main")),
            .init(.withheld, L10n.text("Local draft only"))
        ]
        return VStack(alignment: .leading, spacing: 6) {
            ComparisonScopePart(number: number, text: snapshot.slots[index])
            DesktopPicker(L10n.text("Recipients for part \(number)"),
                          selection: selection, options: options,
                          placeholder: L10n.text("Choose recipients"), showsLabel: false)
                .accessibilityIdentifier("comparison-scope-choice-\(number)")
        }
    }

    private func explanation(_ text: String) -> some View {
        Text(verbatim: text)
            .desktopUIFont(.callout)
            .foregroundStyle(DesktopSecondary())
            .fixedSize(horizontal: false, vertical: true)
    }

    private var unavailable: some View {
        Text(verbatim: L10n.text("Go back and check the question and both originals."))
            .desktopUIFont(.callout).foregroundStyle(DesktopWarning())
            .fixedSize(horizontal: false, vertical: true)
    }
}

private struct ComparisonScopePart: View {
    let number: Int
    let text: String
    @ViewState private var expanded = false

    var body: some View {
        DisclosureGroup(isExpanded: $expanded) {
            Text(verbatim: text)
                .desktopContentFont()
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityIdentifier("comparison-scope-part-\(number)")
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: L10n.text("Part \(number)"))
                    .desktopUIFont(.body, weight: .medium)
                if !expanded {
                    Text(verbatim: text.trimmingCharacters(in: .whitespacesAndNewlines))
                        .desktopUIFont(.callout)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .accessibilityIdentifier("comparison-scope-expand-\(number)")
    }
}

struct ComparisonScopePreview: View {
    let delivery: ComparisonDelivery
    let originals: [String]

    var body: some View {
        let prefix = delivery.mode == .home ? "S" : "I"
        VStack(alignment: .leading, spacing: 10) {
            if delivery.mode == .home && originals.count != 2 {
                Text(verbatim: L10n.text("Go back and select both original messages again."))
                    .desktopUIFont(.callout).foregroundStyle(DesktopWarning())
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                if !delivery.separateChecks {
                    stage(L10n.text("Planning"), text: delivery.question(for: .planning), id: "planning")
                }
                if delivery.mode == .inline {
                    Text(verbatim: L10n.text("Coordination can receive the check type, source numbers and task status only."))
                        .desktopUIFont(.callout)
                        .foregroundStyle(DesktopSecondary())
                        .fixedSize(horizontal: false, vertical: true)
                }
                Divider()
                stage(delivery.separateChecks ? L10n.text("\(prefix)1 assistant") :
                      L10n.text("\(prefix)1 assistant, if assigned"),
                      text: delivery.question(for: .first), id: "first", sources: [0])
                Divider()
                stage(delivery.separateChecks ? L10n.text("\(prefix)2 assistant") :
                      L10n.text("\(prefix)2 assistant, if assigned"),
                      text: delivery.question(for: .second), id: "second", sources: [1])
                Divider()
                stage(L10n.text("Main answer"),
                      text: delivery.question(for: .answer), id: "answer", sources: [0, 1])
                Text(verbatim: delivery.separateChecks ? L10n.text("The main model also receives any reports with verified quotes.") : L10n.text("The main model also receives any reports with verified quotes. If it works alone, it still receives both originals and the same selected text."))
                    .desktopUIFont(.callout)
                    .foregroundStyle(DesktopSecondary())
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .lineLimit(nil)
        .frame(maxWidth: .infinity, alignment: .leading)
        .privacySensitive()
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("comparison-scope-preview")
    }

    private func stage(_ title: String, text: String, id: String, sources: [Int] = []) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(verbatim: title)
                .desktopUIFont(.body, weight: .semibold)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)
            if text.isEmpty {
                Text(verbatim: L10n.text("No question text."))
                    .desktopUIFont(.callout)
                    .foregroundStyle(DesktopSecondary())
            } else {
                passage(text, id: id)
            }
            // Inline questions already contain their assigned originals.
            // Home sends them separately, in the original selection order.
            if delivery.mode == .home {
                ForEach(sources, id: \.self) { index in
                    if originals.indices.contains(index) {
                        Text(verbatim: L10n.text("Original S\(index + 1)"))
                            .desktopUIFont(.callout, weight: .medium)
                            .foregroundStyle(DesktopSecondary())
                        passage(originals[index], id: "\(id)-original-\(index + 1)")
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func passage(_ text: String, id: String) -> some View {
        Text(verbatim: text)
            .desktopContentFont()
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier("comparison-scope-\(id)")
    }
}

extension EnvironmentValues {
    @Entry var comparisonCopyFocus: Int = 0
}

struct ComparisonCopyLocation: View {
    static let anchor = "comparison-copy-choice"
    @Binding var request: Int
    var body: some View {
        Button(L10n.text("Review and confirm duplicate text")) { request += 1 }
            .desktopLink()
            .accessibilityIdentifier("comparison-copy-location")
    }
}

private struct ComparisonCopyReview: View {
    @Binding var draft: ComparisonDraft
    let shown: ComparisonDraft
    @FocusState private var focused: Bool
    @Environment(\.comparisonCopyFocus) private var focusRequest

    private func recipients(_ copy: ComparisonDraft.OtherCopies) -> [String] {
        let prefix = shown.mode == .home ? "S" : "I"
        var destinations = [[String]](repeating: [], count: 4)
        for n in copy.originals { destinations[n].append("\(prefix)\(n)") }
        for n in copy.sent {
            let bits = (shown.partNumbers(for: .first).contains(n) ? 1 : 0) +
                       (shown.partNumbers(for: .second).contains(n) ? 2 : 0)
            destinations[bits].append(L10n.text("part \(n)"))
        }
        return destinations.indices.compactMap { bits in
            guard !destinations[bits].isEmpty else { return nil }
            let sources = destinations[bits].joined(separator: L10n.text(", ", id: "list.separator"))
            let main = L10n.text("Part \(copy.local)’s text goes to the main model with \(sources).")
            if bits == 0 { return main }
            let actor = bits == 3 ? L10n.text("Both assistants")
                : L10n.text("The \(prefix)\(bits) assistant")
            return main + (shown.separateChecks
                ? (bits == 3 ? L10n.text(" \(actor) also get it.") : L10n.text(" \(actor) also gets it."))
                : L10n.text(" \(actor) will also get it if assigned."))
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Divider()
            Text(verbatim: L10n.text("Where the other copies go"))
                .desktopUIFont(.body, weight: .semibold)
            if shown.changedCopyReview {
                Text(verbatim: L10n.text("The selection changed. Confirm the new scope."))
                    .desktopUIFont(.callout).foregroundStyle(DesktopWarning())
            }
            ForEach(shown.otherCopies, id: \.local) { copy in
                Text(verbatim: recipients(copy).joined(separator: "\n")).desktopUIFont(.callout)
            }
            Toggle(L10n.text("I agree to send this text as shown above"),
                   isOn: Binding(get: { shown.copiesApproved }, set: { next in
                       guard draft == shown else { return }
                       draft.setCopiesApproved(next)
                   }))
                .focused($focused)
                .accessibilityIdentifier("comparison-copy-approval")
                .id(ComparisonCopyLocation.anchor)
                .onChange(of: focusRequest) { _, _ in focused = true }
        }
        .fixedSize(horizontal: false, vertical: true)
    }
}
