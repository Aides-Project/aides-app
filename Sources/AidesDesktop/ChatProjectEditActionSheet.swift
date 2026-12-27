import AidesCore
import SwiftUI

/// Read-only detail until the user explicitly accepts a bounded selection,
/// rejects a review or requests the displayed subset of recoverable files.
struct ChatProjectEditActionSheet: View {
    let workspace: Workspace
    let panel: EditActionPanel
    let refresh: () -> Void
    let submit: (EditSubmission) -> Void

    @Environment(\.dismiss) private var dismiss
    @ViewState private var selected = Set<UUID>()
    @ViewState private var expanded = Set<UUID>()

    private var results: ProjectEditResults { panel.results }
    private var current: Bool { panel.scope == EditActionScope(workspace, results: results) }

    private var title: String {
        switch panel.review?.action {
        case .apply: ccText("Review file changes", "复核文件修改")
        case .undo: ccText("Review undo", "复核撤销操作")
        case .redo: ccText("Review redo", "复核重做操作")
        case nil: ccText("Check file results", "核对文件结果")
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                DesktopSectionHeader(title)
                Spacer()
                Button(L10n.text("Close")) { dismiss() }.keyboardShortcut(.cancelAction)
            }
            Divider()
            if current {
                let options = EditRecoveryOptions(results)
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        context
                        if let review = panel.review {
                            reviewHeader(review)
                        } else {
                            recoveryHeader(options)
                        }
                        ForEach(rows) { file in
                            Divider()
                            row(file, options: options)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading).padding(3)
                }
                Divider()
                SettingsActions(alignment: .trailing) {
                    if let review = panel.review {
                        decision(review)
                    } else {
                        Button(ccText("Check again", "重新核对")) { dismiss(); refresh() }
                        if !options.blocked.isEmpty {
                            restore(.undo, items: options.undo)
                            restore(.redo, items: options.redo)
                        }
                    }
                }
                .disabled(EditActionGate.shared.busy(panel.scope.key))
            }
        }
        .desktopUIFont(.body).padding(18).privacySensitive().buttonStyle(.desktopFlat)
        .onChange(of: current, initial: true) {
            if !current { selected = []; expanded = []; dismiss() }
        }
    }

    private var rows: [ProjectEditFile] {
        guard let review = panel.review else { return EditReading(results.files).files }
        return results.files.filter { $0.operation == review.id }
    }

    @ViewBuilder private var context: some View {
        if let project = workspace.state.projects.first(where: { $0.id == results.project }) {
            ReviewField(title: ccText("Project", "项目"), value: project.name)
        }
        ReviewField(title: ccText("Execution device", "执行设备"), value: workspace.deviceLabel(results.target))
    }

    @ViewBuilder private func reviewHeader(_ review: ProjectEditReview) -> some View {
        ActivityExpiry(date: review.expires)
        Text(ccText("This operation needs your approval. Only checked changes will run, in order. Unchecked changes will be rejected. Earlier changes may remain if a later one fails.",
                    "此操作需要你确认。仅按顺序执行勾选的变更，其余将被拒绝。后续操作失败时，已完成的变更可能保留。"))
        if rows.contains(where: { $0.kind == .delete }) {
            Text(ccText("Deleted files move to protected recovery.", "删除的文件将移到受保护的恢复区。"))
                .foregroundStyle(DesktopWarning())
        }
        SettingsActions {
            Button(L10n.text("Select all")) { selected = Set(review.selected) }
            Button(L10n.text("Clear selection")) { selected = [] }
        }
    }

    @ViewBuilder private func recoveryHeader(_ options: EditRecoveryOptions) -> some View {
        Text(EditReading(results.files).title).desktopUIFont(.headline)
        if options.blocked.contains(where: { $0.reason == "conflict" }) ||
            options.issues.contains(where: { $0.status == .conflict }) {
            Text(ccText("Changed files are excluded. Compare the recorded changes with the current files and ask for a new proposal if needed.",
                        "存在冲突的文件不会被覆盖。可对照本轮记录和当前文件，必要时请 Aides 重新生成方案。"))
                .foregroundStyle(DesktopWarning())
        }
        if options.issues.contains(where: { $0.status == .unknown || $0.status == .dispatched }) {
            Text(ccText("Check the target Mac and refresh before taking further action. Nothing is resent.",
                        "请检查目标设备并重新核对结果。不会重复发送操作。"))
        }
        if !options.blocked.isEmpty {
            Text(ccText("Only eligible changes below can be restored. Other files will stay as they are.",
                        "仅下方标明可撤销或可重做的文件能恢复，其余文件保持原样。"))
        }
    }

    @ViewBuilder private func row(_ file: ProjectEditFile, options: EditRecoveryOptions) -> some View {
        let path = [file.name, file.destination].compactMap { $0 }.map(ProjectLineDiff.visible).joined(separator: " → ")
        let name = EditReading.kind(file) + "  " + path
        if panel.review != nil {
            Toggle(isOn: Binding(get: { selected.contains(file.id) }, set: { checked in
                if checked { selected.insert(file.id) } else { selected.remove(file.id) }
            })) {
                Text(verbatim: name).fixedSize(horizontal: false, vertical: true)
            }
            .toggleStyle(.checkbox).accessibilityIdentifier("edit-approve-\(file.id)")
        } else {
            Text(verbatim: name).fixedSize(horizontal: false, vertical: true)
            Text(verbatim: status(file, options: options)).foregroundStyle(ReviewSecondary())
        }
        let open = expanded.contains(file.id)
        Button(open ? ccText("Collapse changes", "收起更改") : ccText("View changes", "查看更改")) {
            if open { expanded.remove(file.id) } else { expanded.insert(file.id) }
        }.desktopLink().accessibilityHint(Text(verbatim: path))
        if open {
            ChatProjectEditDiff(workspace: workspace, results: results, file: file, refresh: refresh)
        }
    }

    private func status(_ file: ProjectEditFile, options: EditRecoveryOptions) -> String {
        if options.undo.contains(file.id) { return ccText("Can undo", "可撤销") }
        if options.redo.contains(file.id) { return ccText("Undone, can redo", "已撤销，可重做") }
        if file.reason == "review" { return ccText("Awaiting approval", "等待确认") }
        if file.reason == "unknown" { return ccText("Result unknown", "结果待核实") }
        return EditReading.status(file) ?? ccText("Recovery unavailable", "暂时无法恢复")
    }

    @ViewBuilder private func decision(_ review: ProjectEditReview) -> some View {
        let reject = selected.isEmpty
        let label = reject ? ccText("Reject all", "全部拒绝") :
            ccText("Approve once (\(selected.count))", "仅批准本次（\(selected.count)）")
        let destructive = rows.contains { selected.contains($0.id) && $0.kind == .delete }
        Button(role: destructive ? .destructive : nil) {
            guard current, let request = results.editDecision(review, selection: selected)
            else { dismiss(); refresh(); return }
            submit(request)
        } label: { Text(verbatim: label) }
        .buttonStyle(DesktopButtonStyle(prominent: !reject))
        .accessibilityIdentifier("edit-confirm-review")
    }

    @ViewBuilder private func restore(_ action: ProjectEditDirection, items: [UUID]) -> some View {
        let count = items.count
        if count > 0 {
            let label = action == .undo ? ccText("Undo only these \(count)", "只撤销这 \(count) 个") :
                ccText("Redo only these \(count)", "只重做这 \(count) 个")
            Button(label) {
                guard current, let request = results.reversal(action, items: items)
                else { dismiss(); refresh(); return }
                submit(request)
            }.accessibilityIdentifier("edit-only-\(action.rawValue)")
        }
    }
}
