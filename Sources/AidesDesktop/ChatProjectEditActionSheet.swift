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
    @ViewState private var exporting = false
    @ViewState private var selected = Set<UUID>()
    @ViewState private var expanded = Set<UUID>()

    private var results: ProjectEditResults { panel.results }
    private var current: Bool { panel.scope == EditActionScope(workspace, results: results) }

    private var title: String {
        if let review = panel.review, rows.first?.directoryPaths != nil {
            return switch review.action {
            case .apply: ccText("Review folder creation", "复核创建文件夹")
            case .undo: ccText("Review undo", "复核撤销操作")
            case .redo: ccText("Review redo", "复核重做操作")
            }
        }
        return switch panel.review?.action {
        case .apply: ccText("Review file changes", "复核文件修改")
        case .undo: ccText("Review undo", "复核撤销操作")
        case .redo: ccText("Review redo", "复核重做操作")
        case nil: ccText("Check results", "核对结果")
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                DesktopSectionHeader(title)
                Spacer()
                Button(L10n.text("Close")) { dismiss() }.keyboardShortcut(.cancelAction).disabled(exporting)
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
        .onPreferenceChange(SettingsBusyKey.self) { exporting = $0 }
        .interactiveDismissDisabled(exporting || panel.review != nil)
        .modalBackdropDismiss(disabled: exporting || panel.review != nil)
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
        if rows.first?.directoryPaths != nil {
            Text(ccText("Review all listed levels together. Paths are relative to the authorized project folder.",
                        "请一并确认下列各层文件夹。路径相对于已授权的项目文件夹。"))
        } else {
            fileInstructions(review)
        }
    }

    @ViewBuilder private func fileInstructions(_ review: ProjectEditReview) -> some View {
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
            Text(ccText("Conflicting changes are excluded. Compare the recorded changes with the current project and ask for a new proposal if needed.",
                        "存在冲突的项不会被覆盖。可对照本轮记录和项目现状，必要时请 Aides 重新生成方案。"))
                .foregroundStyle(DesktopWarning())
        }
        if options.issues.contains(where: { $0.status == .unknown || $0.status == .dispatched }) {
            Text(ccText("Check the target Mac and refresh before taking further action. Nothing is resent.",
                        "请检查目标设备并重新核对结果。不会重复发送操作。"))
        }
        if !options.blocked.isEmpty {
            Text(ccText("Only eligible changes below can be restored. Everything else will stay as it is.",
                        "仅下方标明可撤销或可重做的项能恢复，其余内容保持原样。"))
        }
    }

    @ViewBuilder private func row(_ file: ProjectEditFile, options: EditRecoveryOptions) -> some View {
        if let paths = file.directoryPaths {
            Text(EditReading.kind(file)).desktopUIFont(.headline)
            if panel.review == nil {
                Text(verbatim: status(file, options: options)).foregroundStyle(ReviewSecondary())
            }
            ChatProjectEditDirectory(paths: paths)
        } else {
            fileRow(file, options: options)
        }
    }

    @ViewBuilder private func fileRow(_ file: ProjectEditFile, options: EditRecoveryOptions) -> some View {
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
        if file.status == .unknown {
            ChatProjectEditOriginal(workspace: workspace, results: results, file: file, refresh: refresh)
        }
        if file.status != .unknown || (file.expires ?? .distantPast) > .now {
            let open = expanded.contains(file.id)
            Button(open ? ccText("Collapse changes", "收起更改") : ccText("View changes", "查看更改")) {
                if open { expanded.remove(file.id) } else { expanded.insert(file.id) }
            }.desktopLink().accessibilityHint(Text(verbatim: path))
            if open {
                ChatProjectEditDiff(workspace: workspace, results: results, file: file, refresh: refresh)
            }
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
        if let folder = rows.first, folder.directoryPaths != nil {
            Button(ccText("Reject", "拒绝")) { decide(review, selection: []) }
                .accessibilityIdentifier("edit-reject-folder")
            Button(role: folder.kind == .delete ? .destructive : nil) {
                decide(review, selection: [folder.id])
            } label: {
                Text(EditReading.kind(folder))
            }
            .buttonStyle(DesktopButtonStyle(prominent: true))
            .accessibilityIdentifier("edit-confirm-review")
        } else {
            fileDecision(review)
        }
    }

    private func decide(_ review: ProjectEditReview, selection: Set<UUID>) {
        guard current, let request = results.editDecision(review, selection: selection)
        else { dismiss(); refresh(); return }
        submit(request)
    }

    private func fileDecision(_ review: ProjectEditReview) -> some View {
        let reject = selected.isEmpty
        let label = reject ? ccText("Reject all", "全部拒绝") :
            ccText("Approve once (\(selected.count))", "仅批准本次（\(selected.count)）")
        let destructive = rows.contains { selected.contains($0.id) && $0.kind == .delete }
        return Button(role: destructive ? .destructive : nil) {
            decide(review, selection: selected)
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
