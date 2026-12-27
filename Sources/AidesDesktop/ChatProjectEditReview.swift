import AidesCore
import SwiftUI

struct ChatProjectEditReview: View {
    @Environment(\.desktopPalette) private var palette
    let plan: ProjectEditPlan
    let device: String
    let undoable: Bool
    let decide: (ProjectEditDecision) -> Void
    let reverse: () -> Void
    var context: ProjectEditContext? = nil
    var awaitingReceipt = false
    @ViewState private var presenter = WorkspacePresentation()
    @ViewState private var selection = ProjectEditSelection()
    @ViewState private var confirming: ProjectEditDecision?
    @ViewState private var expanded: ProjectEditItem?
    @ViewState private var diffs: [UUID: ProjectLineDiff] = [:]

    private var pending: [ProjectEditItem] { plan.items.filter { $0.status == .pending } }
    private var reviewing: Bool { plan.sequence == 1 && !pending.isEmpty && !awaitingReceipt }
    private var total: String {
        let items = plan.items.filter { $0.status == (plan.sequence == 1 ? .pending : .verified) }
        let added = items.reduce(0) { $0 + (diffs[$1.id]?.added ?? 0) }
        let removed = items.reduce(0) { $0 + (diffs[$1.id]?.removed ?? 0) }
        let title = plan.sequence == 1
            ? ccText("Proposed files (\(items.count))", "提议变更的文件（\(items.count)）")
            : ccText("Verified files (\(items.count))", "已核验的文件（\(items.count)）")
        return "\(title)   +\(added)  −\(removed)"
    }

    var body: some View {
        let ready = diffs.count == plan.items.filter { $0.status != .unavailable }.count
        VStack(alignment: .leading, spacing: 10) {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    context
                    ReviewField(title: ccText("Execution device", "执行设备"), value: device)
                    if awaitingReceipt || plan.hasUnknownOutcome {
                        Label(ccText("Check the receipt and files on the execution device. The decision will not be sent again.",
                                     "请核对回执和执行设备上的文件。不会重复提交本次决定。"),
                              systemImage: "questionmark.circle")
                            .foregroundStyle(DesktopWarning())
                    }
                    if let original = plan.undoOf {
                        Text(L10n.text("Undo of \(original.uuidString.prefix(8)). Only verified changes are considered."))
                    }
                    if reviewing {
                        Text(L10n.text("Decide by \(formatted(plan.expires)). Unchecked files will be rejected."))
                    }
                    Text(L10n.text("Recovery ends \(formatted(plan.recoveryExpires))."))
                        .foregroundStyle(ReviewSecondary())
                    if ready {
                        Text(total).desktopUIFont(.headline)
                        if diffs.values.contains(where: \.replacedRange) {
                            Text(L10n.text("Large changes count the entire range between matching ends as replaced."))
                        }
                        ForEach(plan.items) { item in
                            Divider()
                            row(item)
                        }
                    } else { ProgressView().frame(maxWidth: .infinity) }
                }.frame(maxWidth: .infinity, alignment: .leading).padding(2)
            }
            if ready, reviewing {
                Divider()
                ViewThatFits(in: .horizontal) {
                    HStack { selectionActions; Spacer(); reviewButton }
                    VStack(alignment: .trailing, spacing: 6) {
                        HStack { selectionActions }
                        reviewButton
                    }.frame(maxWidth: .infinity, alignment: .trailing)
                }
            } else if ready, undoable {
                Button(L10n.text("Review undo…"), action: reverse)
                    .accessibilityIdentifier("project-edits-undo")
            }
        }
        .buttonStyle(.desktopFlat)
        .preference(key: SettingsDraftKey.self, value: reviewing && !selection.ids.isEmpty)
        .preference(key: SettingsBusyKey.self, value: confirming != nil)
        .task(id: plan.id) {
            let items = plan.items
            let computed = await Task.detached(priority: .userInitiated) {
                var result = [UUID: ProjectLineDiff]()
                for item in items where item.status != .unavailable {
                    result[item.id] = ProjectLineDiff(before: item.before, after: item.after)
                }
                return result
            }.value
            if !Task.isCancelled { diffs = computed }
        }
        .background { WorkspaceWindowAnchor(owner: presenter).allowsHitTesting(false).accessibilityHidden(true) }
        .sheet(item: $expanded) { item in
            if let diff = diffs[item.id] {
                ProjectEditDifference(item: item, diff: diff, device: device)
                    .background(palette.surface.color)
                    .managementSheetSize(ManagementLayout.preferred(presenter.window))
                    .modalBackdropDismiss()
            }
        }
        .sheet(isPresented: Binding(get: { confirming != nil }, set: { if !$0 { confirming = nil } })) {
            if let confirming {
                confirmation(confirming)
                    .background(palette.surface.color)
                    .reviewSheetSize(width: 600, height: 500, presenter: presenter)
                    .interactiveDismissDisabled()
            }
        }
    }

    private func formatted(_ date: Date) -> String {
        date.formatted(.dateTime.month().day().hour().minute().second().locale(L10n.locale))
    }

    @ViewBuilder private var selectionActions: some View {
        Button(L10n.text("Select all")) { selection.all(in: plan, accepted: true) }
        Button(L10n.text("Clear selection")) { selection.all(in: plan, accepted: false) }
    }

    private var reviewButton: some View {
        Button(selection.ids.isEmpty ? L10n.text("Reject all…") :
            ccText("Review selected (\(selection.ids.count))…", "复核所选文件（\(selection.ids.count)）…")) {
            confirming = selection.decision(for: plan, at: .now)
        }.buttonStyle(DesktopButtonStyle(prominent: !selection.ids.isEmpty))
            .accessibilityIdentifier("project-edits-review-selection")
    }

    @ViewBuilder private func row(_ item: ProjectEditItem) -> some View {
        let eligible = reviewing && item.status == .pending
        HStack(alignment: .top) {
            if eligible {
                Toggle(isOn: Binding(get: { selection.ids.contains(item.id) },
                    set: { selection.set(item, accepted: $0) })) {
                    Text(item.operation)
                }
                .toggleStyle(.checkbox)
                .accessibilityIdentifier("project-edits-select-" + item.id.uuidString)
            } else {
                Text(item.operation).fontWeight(.medium)
            }
            Spacer(minLength: 4)
            Text(item.reviewStatus).foregroundStyle(ReviewSecondary())
        }
        if let reason = item.reviewReason {
            Text(reason).foregroundStyle(DesktopWarning())
        }
        if let diff = diffs[item.id] {
            SettingsActions {
                Text(verbatim: "+\(diff.added)  −\(diff.removed)").desktopCodeFont()
                Button(L10n.text("View diff…")) { expanded = item }
                    .accessibilityIdentifier("project-edits-diff-" + item.id.uuidString)
                    .accessibilityLabel(L10n.text("View diff for \(item.name)"))
            }
            if item.before == "" || item.after == "" {
                Text(item.after == "" ? L10n.text("Empty result file") : L10n.text("Empty original file"))
                    .foregroundStyle(ReviewSecondary())
            }
            ForEach(diff.rows.lazy.filter(\.changed).prefix(3).map { $0 }) { line in
                ProjectEditLine(line: line).lineLimit(2)
            }
        } else if item.reason == "limit" || item.reason == "binary" {
            Text(verbatim: "\(item.beforeBytes) B").desktopCodeFont()
        }
    }

    private func confirmation(_ bound: ProjectEditDecision) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            DesktopSectionHeader(L10n.text("Confirm file decisions"))
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    context?.target
                    ReviewField(title: ccText("Execution device", "执行设备"), value: device)
                    ActivityExpiry(date: min(plan.expires, plan.recoveryExpires))
                    if !bound.selected.isEmpty {
                        Text(L10n.text("Files are applied one at a time. A failure can leave earlier changes in place. Deletions go to protected recovery."))
                            .foregroundStyle(DesktopWarning())
                    }
                    Divider()
                    ForEach(pending) { item in
                        let accepted = bound.selected.contains(item.id)
                        VStack(alignment: .leading, spacing: 4) {
                            Label(accepted ? L10n.text("Apply") : L10n.text("Reject"),
                                  systemImage: accepted ? "checkmark.circle" : "xmark.circle")
                                .desktopUIFont(.callout, weight: .medium)
                            Text(verbatim: item.operation).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
            Divider()
            SettingsActions(alignment: .trailing) {
                Button(L10n.text("Cancel"), role: .cancel) { confirming = nil }.keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("project-edits-cancel-confirmation")
                Button(role: .destructive) {
                    guard confirming == bound, selection.decision(for: plan, at: .now) == bound else { return }
                    confirming = nil
                    decide(bound)
                } label: {
                    Text(bound.selected.isEmpty ? L10n.text("Reject all") :
                        plan.undoOf == nil ? L10n.text("Apply once") : L10n.text("Undo once"))
                }
                .accessibilityIdentifier("project-edits-confirm")
            }
        }.desktopUIFont(.body).padding(16).privacySensitive()
    }
}

private extension ProjectEditItem {
    var operation: String {
        kind.reviewTitle + "\n" + ProjectLineDiff.visible(name) +
            (destination.map { " → " + ProjectLineDiff.visible($0) } ?? "")
    }

    var reviewStatus: String {
        switch status {
        case .pending: L10n.text("Proposed")
        case .denied: L10n.text("Rejected")
        case .dispatched: L10n.text("Dispatched")
        case .verified: L10n.text("Verified on disk")
        case .conflict: L10n.text("Conflict")
        case .failed: L10n.text("Failed")
        case .unknown: L10n.text("Unknown result")
        case .skipped: L10n.text("Skipped")
        case .unavailable: L10n.text("Unavailable")
        }
    }

    var reviewReason: String? {
        switch reason {
        case "binary": L10n.text("Binary or non-UTF-8 file. Text review unavailable.")
        case "limit": L10n.text("File or plan exceeds the review limit.")
        case "unreadable": L10n.text("The file or recovery copy cannot be read safely.")
        case "conflict": L10n.text("File, destination or access changed. Review again.")
        case "unchanged": L10n.text("Identical contents.")
        case "unknown": L10n.text("Check the file on the host before retrying.")
        case "cancelled": L10n.text("Cancelled")
        case "disk": L10n.text("The host could not save this file.")
        case "consumed": L10n.text("Already reversed or awaiting verification.")
        default: nil
        }
    }
}

private struct ProjectEditLine: View {
    let line: ProjectLineDiff.Row

    var body: some View {
        let old = line.old.map(String.init) ?? "–"
        let new = line.new.map(String.init) ?? "–"
        let ending = line.ending.isEmpty ? L10n.text("No final newline") : line.ending
        let kind = line.old == nil ? L10n.text("Added line") :
            line.new == nil ? L10n.text("Removed line") : L10n.text("Context line")
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(verbatim: "\(old) \(new) \(line.sign)").fixedSize()
            Text(verbatim: line.text).textSelection(.enabled)
            Spacer(minLength: 0)
            Text(ending).foregroundStyle(ReviewSecondary())
        }
        .desktopCodeFont().padding(3)
        .background(line.changed ? (line.old == nil ? Color.green : Color.red).opacity(0.11) : Color.clear)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: ccText(
            "\(kind), old \(old), new \(new), \(line.text), \(ending)",
            "\(kind)，原行号 \(old)，新行号 \(new)，\(line.text)，\(ending)")))
    }
}

private struct ProjectEditDifference: View {
    let item: ProjectEditItem
    let diff: ProjectLineDiff
    let device: String
    @Environment(\.dismiss) private var dismiss
    @ViewState private var complete = false
    @ViewState private var context: [Int] = []
    @ViewState private var page = 0
    private let size = 120

    var body: some View {
        let count = complete ? diff.rows.count : context.count
        let range = min(page * size, count)..<min((page + 1) * size, count)
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                DesktopSectionHeader(L10n.text("Read-only"))
                Spacer()
                Button(L10n.text("Close")) { dismiss() }.keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("project-edits-close-diff")
            }
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    Text(verbatim: item.operation).desktopUIFont(.headline)
                    ReviewField(title: ccText("Execution device", "执行设备"), value: device)
                    Text(verbatim: "\(item.beforeBytes) → \(item.afterBytes) B").desktopCodeFont()
                    SettingsActions {
                        Toggle(L10n.text("Show all lines"), isOn: $complete).toggleStyle(.checkbox)
                            .onChange(of: complete) { page = 0 }
                        Button(L10n.text("Copy full diff")) {
                            let text = diff.copyText(from: item.before == nil ? nil : item.name,
                                                     to: item.after == nil ? nil : item.destination ?? item.name)
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(text, forType: .string)
                        }
                    }
                    Text(ccText("Original and new line numbers, change, text and line ending",
                                "原行号、新行号、变更、文本和行尾")).foregroundStyle(ReviewSecondary())
                    ScrollView(.horizontal) {
                        VStack(alignment: .leading, spacing: 1) {
                            if diff.rows.isEmpty {
                                Text(L10n.text("Empty file"))
                            } else if count == 0 {
                                Text(L10n.text("Identical contents."))
                            }
                            ForEach(range, id: \.self) { i in
                                let index = complete ? i : context[i]
                                if !complete {
                                    let gap = index - (i == 0 ? 0 : context[i - 1] + 1)
                                    if gap > 0 { folded(gap) }
                                }
                                ProjectEditLine(line: diff.rows[index])
                                if !complete && i + 1 == count && index + 1 < diff.rows.count {
                                    folded(diff.rows.count - index - 1)
                                }
                            }
                        }
                    }
                    DisclosureGroup(ccText("Content digests (SHA-256)", "内容摘要（SHA-256）")) {
                        Text(verbatim: (item.beforeDigest ?? "—") + " → " + (item.afterDigest ?? "—"))
                            .desktopCodeFont().textSelection(.enabled)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }.id(page * 2 + (complete ? 1 : 0))
            if count > size {
                HStack {
                    Button(L10n.text("Previous")) { page -= 1 }.disabled(page == 0)
                    Text(verbatim: "\(page + 1) / \((count + size - 1) / size)")
                    Button(L10n.text("Next")) { page += 1 }.disabled(range.upperBound == count)
                }
            }
        }
        .privacySensitive().desktopUIFont(.body).padding(16)
        .onAppear { context = diff.contextIndices() }
    }

    private func folded(_ count: Int) -> some View {
        Text(L10n.text("\(count) unchanged lines folded")).desktopUIFont(.caption).foregroundStyle(ReviewSecondary())
    }
}
