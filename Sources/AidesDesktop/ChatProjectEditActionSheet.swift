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
            case .apply: L10n.text("Review folder creation")
            case .undo: L10n.text("Review undo")
            case .redo: L10n.text("Review redo")
            }
        }
        return switch panel.review?.action {
        case .apply: L10n.text("Review file changes")
        case .undo: L10n.text("Review undo")
        case .redo: L10n.text("Review redo")
        case nil: L10n.text("Check results")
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
                        Button(L10n.text("Check again", id: "chatProjectEditActionSheet.checkAgain")) { dismiss(); refresh() }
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
            ReviewField(title: L10n.text("Project"), value: project.name)
        }
        ReviewField(title: L10n.text("Execution device"), value: workspace.deviceLabel(results.target))
    }

    @ViewBuilder private func reviewHeader(_ review: ProjectEditReview) -> some View {
        ApprovalExpiry(date: review.expires)
        if rows.first?.directoryPaths != nil {
            Text(L10n.text("Review all listed levels together. Paths are relative to the authorized project folder."))
        } else {
            fileInstructions(review)
        }
    }

    @ViewBuilder private func fileInstructions(_ review: ProjectEditReview) -> some View {
        Text(L10n.text("This operation needs your approval. Only checked changes will run, in order. Unchecked changes will be rejected. Earlier changes may remain if a later one fails."))
        if rows.contains(where: { $0.kind == .delete }) {
            Text(L10n.text("Deleted files move to protected recovery."))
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
            Text(L10n.text("Conflicting changes are excluded. Compare the recorded changes with the current project and ask for a new proposal if needed."))
                .foregroundStyle(DesktopWarning())
        }
        if options.issues.contains(where: { $0.status == .unknown || $0.status == .dispatched }) {
            Text(L10n.text("Check the target Mac and refresh before taking further action. Nothing is resent."))
        }
        if !options.blocked.isEmpty {
            Text(L10n.text("Only eligible changes below can be restored. Everything else will stay as it is."))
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
            Button(open ? L10n.text("Collapse changes") : L10n.text("View changes")) {
                if open { expanded.remove(file.id) } else { expanded.insert(file.id) }
            }.desktopLink().accessibilityHint(Text(verbatim: path))
            if open {
                ChatProjectEditDiff(workspace: workspace, results: results, file: file, refresh: refresh)
            }
        }
    }

    private func status(_ file: ProjectEditFile, options: EditRecoveryOptions) -> String {
        if options.undo.contains(file.id) { return L10n.text("Can undo") }
        if options.redo.contains(file.id) { return L10n.text("Undone, can redo") }
        if file.reason == "review" { return L10n.text("Awaiting approval", id: "chatProjectEditActionSheet.awaitingApproval") }
        if file.reason == "unknown" { return L10n.text("Result unknown", id: "chatProjectEditActionSheet.resultUnknown") }
        return EditReading.status(file) ?? L10n.text("Recovery unavailable")
    }

    @ViewBuilder private func decision(_ review: ProjectEditReview) -> some View {
        if let folder = rows.first, folder.directoryPaths != nil {
            Button(L10n.text("Reject")) { decide(review, selection: []) }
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
        let label = reject ? L10n.text("Reject all") :
            L10n.text("Approve once (\(selected.count))")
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
            let label = action == .undo ? L10n.text("Undo only these \(count)") :
                L10n.text("Redo only these \(count)")
            Button(label) {
                guard current, let request = results.reversal(action, items: items)
                else { dismiss(); refresh(); return }
                submit(request)
            }.accessibilityIdentifier("edit-only-\(action.rawValue)")
        }
    }
}
