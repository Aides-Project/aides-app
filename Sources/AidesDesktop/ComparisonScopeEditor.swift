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
            : ccText("Other copies of local text will also be sent. Check each part.",
                     "留在本机的文字另有副本会发送，请核对各段去向。")
        return notice + "\n" + countSummary
    }

    func copyNotice(_ copy: OtherCopies) -> String {
        let prefix = mode == .home ? "S" : "I"
        let originals = copy.originals.map { prefix + String($0) }
        let parts = copy.sent.map(String.init)
        let locations = ccText(
            (originals + parts.map { "part " + $0 }).joined(separator: ", "),
            (originals + parts.map { "第 " + $0 + " 段" }).joined(separator: "、"))
        if originals.count == 1, parts.isEmpty {
            return ccText(
                "Part \(copy.local)’s text will be sent with \(locations). This copy stays on this Mac.",
                "第 \(copy.local) 段的文字仍会随原文 \(locations) 发送。这份副本留在本机。")
        }
        return ccText(
            "Part \(copy.local)’s text also goes with \(locations). This copy stays on this Mac.",
            "第 \(copy.local) 段的文字也在 \(locations) 中，会按各自范围发送。这份副本留在本机。")
    }

    private var countSummary: String {
        if allPartsShared {
            if choices.count == 1 {
                return separateChecks ? ccText(
                    "The main model and both assistants get this part. Change recipients to limit access.",
                    "主答和两位助手都会收到这段补充。要限制谁能看到，请改选接收方。") : ccText(
                    "The main model and any assigned assistant get this part. Change recipients to limit access.",
                    "主答会收到这段补充。如有分工，每位助手也会收到。要限制谁能看到，请改选接收方。")
            }
            let count = choices.count
            let parts = count == 1 ? "the one extra part" : "all \(count) extra parts"
            let who = separateChecks ? ccText(
                "The main model and both assistants receive \(parts).",
                "主答和两位助手都会收到全部 \(count) 段补充。") : ccText(
                "The main model receives \(parts). If assigned, each assistant does too.",
                "主答会收到全部 \(count) 段补充。如有分工，每位助手也会收到全部 \(count) 段。")
            return who + ccText(" To limit who sees a part, change its recipients. Text alone can’t do this.",
                                "要限制谁能看到，请逐段选择接收方，不能只写在正文里。")
        }
        let kept = choices.filter { $0 == .withheld }.count
        let sent = choices.count - kept
        let local = kept == 1 ? "1 part stays on this Mac." : "\(kept) parts stay on this Mac."
        if sent == 0 {
            if kept == 0 { return ccText("Both originals only.", "仅发送两条原文") }
            return ccText("Both originals only. \(local)", "仅发送两条原文，\(kept) 段条件仅留本机")
        }
        let amount = sent == 1 ? "1 part" : "\(sent) parts"
        if kept == 0 { return ccText("Both originals and \(amount).", "发送两条原文和 \(sent) 段条件") }
        return ccText("Both originals and \(amount). \(local)", "发送两条原文和 \(sent) 段条件，\(kept) 段仅留本机")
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
                heading(ccText("Check method", "核对方式"))
                DesktopPicker(ccText("Check method", "核对方式"), selection: Binding(
                    get: { shown.separateChecks },
                    set: { next in
                        guard current(shown), supportsSeparateChecks else { return }
                        draft.separateChecks = next
                    }), options: [
                        .init(false, ccText("Let the model decide", "由模型决定是否分工")),
                        .init(true, ccText("Check each message separately", "分别核对两份原文"))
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
                        Text(verbatim: ccText("Preview each step", "预览每一步收到的文字"))
                            .desktopUIFont(.body, weight: .medium)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .accessibilityIdentifier("comparison-scope-disclosure")
                } else if shown.choices.contains(nil) {
                    explanation(ccText(
                        "Choose who gets each unassigned part or keep it in the local draft.",
                        "请为尚未分配的段落选择接收方，或选择仅留本机草稿。"))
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
            heading(ccText("Who gets the originals?", "原文的发送范围"))
            if draft.separateChecks {
                explanation(ccText(
                    "Planning is skipped. Each original gets one subtask. The main model compares both.",
                    "跳过规划，每份原文各安排一项子任务，再由主答合并比较。"))
            } else {
                explanation(ccText(
                    "The model decides whether to split the work using only the type of check and the source numbers. It cannot see your originals or criteria at that step.",
                    "模型只根据核对类型和来源编号决定是否分工。判断时看不到原文或补充条件。"))
            }
            regularScope(prefix)
        }
    }

    @ViewBuilder private func regularScope(_ prefix: String) -> some View {
        explanation(draft.separateChecks ? ccText(
            "The \(prefix)1 and \(prefix)2 assistants each get their own original and the parts you select for them. They can’t see each other’s work.",
            "\(prefix)1 和 \(prefix)2 助手各看对应的原文和你分给它的条件，彼此不能互看。") : ccText(
            "If assigned, the \(prefix)1 and \(prefix)2 assistants each get their own original and the parts you select for them. They can’t see each other’s work.",
            "如有分工，\(prefix)1 和 \(prefix)2 助手各看对应的原文和你分给它的条件，彼此不能互看。"))
        explanation(ccText(
            "The main model always gets both originals and every part you send, plus any reports with verified quotes.",
            "主答会收到两条原文和你允许发送的所有段落。如有附核实引文的报告，也会交给主答。"))
    }

    private func heading(_ text: String) -> some View {
        Text(verbatim: text)
            .desktopUIFont(.body, weight: .semibold)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityAddTraits(.isHeader)
    }

    private func assignments(_ shown: ComparisonDraft, prefix: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            heading(ccText("Choose recipients for each part", "每段条件发给谁"))
            explanation(ccText(
                "Only your choices set the recipients. Instructions in one part won’t change who gets another.",
                "接收范围以每段的选择为准。正文里的要求不会改变其他段的去向。"))
            Text(verbatim: summary(shown.choices))
                .desktopUIFont(.body, weight: .medium)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("comparison-scope-summary")
            if shown.choices.allSatisfy({ $0 == nil }) {
                explanation(ccText("Both assistants and the main model receive shared criteria.",
                                   "共同条件会发给两位助手和主答。"))
                SettingsActions {
                    Button {
                        if current(shown) { draft.shareAll() }
                    } label: {
                        action(ccText("Use all as shared criteria", "全部作为共同条件"))
                    }
                    .accessibilityIdentifier("comparison-scope-share-all")
                    Button {
                        if current(shown) { draft.withholdAll() }
                    } label: {
                        action(ccText("Check originals only, keep all criteria on this Mac", "只核对原文，全部条件留在本机"))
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
                        action(ccText("Reset all choices", "重置全部选择"))
                    }
                    .accessibilityIdentifier("comparison-scope-reset")
                }
                explanation(ccText("Change any part below. Reset all choices to use a bulk option.",
                                   "可逐段修改。要批量设置，请先重置全部选择。"))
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
        let optional = shown.separateChecks ? "" : ccText(" (if assigned)", "（如分工）")
        return VStack(alignment: .leading, spacing: 6) {
            Divider()
            heading(ccText("Who gets each part", "补充段落的去向"))
            if !shown.otherCopies.isEmpty {
                explanation(ccText("A local choice applies to this copy. Other copies follow their own recipients.",
                                   "留在本机的选择只针对这一份。其他副本仍会按各自范围发送。"))
            } else if shown.hasWithheld {
                explanation(ccText(
                    "The model won’t see parts kept on this Mac or the instructions in them. Check that each step has what it needs.",
                    "仅留本机的段落不会发给模型，模型看不到其中的要求。请核对各项所需的条件是否齐全。"))
            } else {
                explanation(ccText(
                    "The main model also receives each part sent to an assistant. Check the recipients for each part.",
                    "发给助手的段落也会发给主答。请逐段核对接收方。"))
            }
            destination(ccText("\(prefix)1 assistant", "\(prefix)1 助手") + optional, shown.partNumbers(for: .first))
            destination(ccText("\(prefix)2 assistant", "\(prefix)2 助手") + optional, shown.partNumbers(for: .second))
            destination(ccText("Main answer", "主答"), shown.partNumbers(for: .answer))
            if shown.hasWithheld {
                destination(ccText("On this Mac only", "仅留本机"), shown.partNumbers(for: nil))
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("comparison-scope-destinations")
    }

    private func destination(_ name: String, _ numbers: [Int]) -> some View {
        let parts = numbers.map(String.init)
        let label = numbers.isEmpty ? ccText("Its original only", "仅对应原文") : ccText(
            (numbers.count == 1 ? "Part " : "Parts ") + parts.joined(separator: ", "),
            "第 " + parts.joined(separator: "、") + " 段")
        return Text(verbatim: name + ccText(" — ", "　") + label)
            .desktopUIFont(.callout, weight: .medium)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func summary(_ choices: [Audience?]) -> String {
        let total = choices.count
        let pending = choices.filter { $0 == nil }.count
        let local = choices.filter { $0 == .withheld }.count
        let sent = total - pending - local
        let parts = total == 1 ? "1 part" : "\(total) parts"
        if pending > 0 {
            return ccText("\(parts), \(pending) undecided", "共 \(total) 段，\(pending) 段未决定")
        }
        return ccText("\(parts), \(sent) to send, \(local) to keep on this Mac",
                      "共 \(total) 段，\(sent) 段发送，\(local) 段仅留本机")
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
            .init(.firstAndMain, ccText("\(prefix)1 assistant and main", "\(prefix)1 助手和主答")),
            .init(.secondAndMain, ccText("\(prefix)2 assistant and main", "\(prefix)2 助手和主答")),
            .init(.main, ccText("Main only", "仅主答")),
            .init(.checksAndMain, ccText("Both assistants and main", "两位助手和主答")),
            .init(.withheld, ccText("Local draft only", "仅留本机草稿"))
        ]
        return VStack(alignment: .leading, spacing: 6) {
            ComparisonScopePart(number: number, text: snapshot.slots[index])
            DesktopPicker(ccText("Recipients for part \(number)", "第 \(number) 段接收方"),
                          selection: selection, options: options,
                          placeholder: ccText("Choose recipients", "选择接收方"), showsLabel: false)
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
        Text(verbatim: ccText("Go back and check the question and both originals.", "请返回核对问题和两条原文。"))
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
                Text(verbatim: ccText("Part \(number)", "第 \(number) 段"))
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
                Text(verbatim: ccText("Go back and select both original messages again.", "请返回重新选择两条原文。"))
                    .desktopUIFont(.callout).foregroundStyle(DesktopWarning())
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                if !delivery.separateChecks {
                    stage(ccText("Planning", "规划"), text: delivery.question(for: .planning), id: "planning")
                }
                if delivery.mode == .inline {
                    Text(verbatim: ccText("Coordination can receive the check type, source numbers and task status only.",
                                          "协调时只发送核对类型、来源编号和任务状态。"))
                        .desktopUIFont(.callout)
                        .foregroundStyle(DesktopSecondary())
                        .fixedSize(horizontal: false, vertical: true)
                }
                Divider()
                stage(delivery.separateChecks ? ccText("\(prefix)1 assistant", "\(prefix)1 助手") :
                      ccText("\(prefix)1 assistant, if assigned", "\(prefix)1 助手（如分工）"),
                      text: delivery.question(for: .first), id: "first", sources: [0])
                Divider()
                stage(delivery.separateChecks ? ccText("\(prefix)2 assistant", "\(prefix)2 助手") :
                      ccText("\(prefix)2 assistant, if assigned", "\(prefix)2 助手（如分工）"),
                      text: delivery.question(for: .second), id: "second", sources: [1])
                Divider()
                stage(ccText("Main answer", "主答"),
                      text: delivery.question(for: .answer), id: "answer", sources: [0, 1])
                Text(verbatim: delivery.separateChecks ? ccText(
                    "The main model also receives any reports with verified quotes.",
                    "如有附核实引文的报告，主答还会收到这些报告。") : ccText(
                    "The main model also receives any reports with verified quotes. If it works alone, it still receives both originals and the same selected text.",
                    "如有附核实引文的报告，主答还会收到这些报告。即使没有分工，主答仍会收到两条原文和相同的已选文字。"))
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
                Text(verbatim: ccText("No question text.", "不发送问题正文。"))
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
                        Text(verbatim: ccText("Original S\(index + 1)", "原文 S\(index + 1)"))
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
        Button(ccText("Review and confirm duplicate text", "查看并确认副本去向")) { request += 1 }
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
            destinations[bits].append(ccText("part \(n)", "第 \(n) 段"))
        }
        return destinations.indices.compactMap { bits in
            guard !destinations[bits].isEmpty else { return nil }
            let sources = destinations[bits].joined(separator: ccText(", ", "、"))
            let main = ccText("Part \(copy.local)’s text goes to the main model with \(sources).",
                              "第 \(copy.local) 段的文字随 \(sources) 发给主答。")
            if bits == 0 { return main }
            let actor = bits == 3 ? ccText("Both assistants", "两位助手")
                : ccText("The \(prefix)\(bits) assistant", "\(prefix)\(bits) 助手")
            return main + (shown.separateChecks
                ? ccText(" \(actor) also \(bits == 3 ? "get" : "gets") it.", "\(actor)也会收到。")
                : ccText(" \(actor) will also get it if assigned.", "如有分工，\(actor)也会收到。"))
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Divider()
            Text(verbatim: ccText("Where the other copies go", "相同文字的发送范围"))
                .desktopUIFont(.body, weight: .semibold)
            if shown.changedCopyReview {
                Text(verbatim: ccText("The selection changed. Confirm the new scope.", "选择已变化，请重新确认。"))
                    .desktopUIFont(.callout).foregroundStyle(DesktopWarning())
            }
            ForEach(shown.otherCopies, id: \.local) { copy in
                Text(verbatim: recipients(copy).joined(separator: "\n")).desktopUIFont(.callout)
            }
            Toggle(ccText("I agree to send this text as shown above", "我确认按上述范围发送相同文字"),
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
