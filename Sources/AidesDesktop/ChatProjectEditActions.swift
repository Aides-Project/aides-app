import AidesCore
import SwiftUI

/// Pin the authority shown to the user, including the pairing lease. A sheet
/// cannot carry a selection to another revision or another workspace.
struct EditActionScope: Equatable {
    let read: EditReadScope
    let state: Int
    var key: EditActionGate.Key { .init(workspace: read.workspaceID, run: read.run) }

    @MainActor init?(_ workspace: Workspace, results: ProjectEditResults) {
        guard let scope = EditReadScope(workspace, run: results.run), !scope.archived,
              scope.matches(results), scope.session.device != nil else { return nil }
        read = scope
        state = workspace.state.revision
    }
}

struct EditActionPanel: Identifiable {
    let id = UUID()
    let scope: EditActionScope
    let results: ProjectEditResults
    let review: ProjectEditReview?
}

struct EditRecoveryOptions {
    let undo: [UUID]
    let redo: [UUID]
    let blocked: [ProjectEditFile]
    let issues: [ProjectEditFile]
    let mixed: Bool

    init(_ results: ProjectEditResults, now: Date = .now) {
        undo = results.reversible(.undo, now: now).map(\.id)
        redo = results.reversible(.redo, now: now).map(\.id)
        let eligible = Set(undo + redo)
        blocked = results.files.filter { $0.status == .verified && $0.reason != "unchanged" &&
            $0.reason != "review" && !eligible.contains($0.id) }
        issues = results.files.filter { $0.status != .verified && $0.status != .pending }
        mixed = results.files.contains { $0.status == .verified && $0.undone } &&
            results.files.contains { $0.status == .verified && !$0.undone && $0.reason != "unchanged" }
    }
}

struct ChatProjectEditActions: View {
    let workspace: Workspace
    let results: ProjectEditResults
    let file: ProjectEditFile?
    let refresh: () -> Void
    @ViewState private var opened: EditActionPanel?
    @ViewState private var presenter = WorkspacePresentation()
    @Environment(\.desktopPalette) private var palette
    private let gate = EditActionGate.shared

    var body: some View {
        if let scope = EditActionScope(workspace, results: results) {
            VStack(alignment: .trailing, spacing: 4) {
                if gate.busy(scope.key) {
                    if file == nil {
                        ProgressView().controlSize(.small)
                            .accessibilityLabel(ccText("Checking the result", "正在核对结果"))
                    }
                } else {
                    controls(scope, options: EditRecoveryOptions(results))
                }
            }
            .buttonStyle(.plain).fontWeight(.regular)
            .background { WorkspaceWindowAnchor(owner: presenter).allowsHitTesting(false).accessibilityHidden(true) }
            .onChange(of: scope) { opened = nil }
            .onChange(of: results) { opened = nil }
            .sheet(item: $opened) { panel in
                ChatProjectEditActionSheet(workspace: workspace, panel: panel, refresh: refresh) { submission in
                    guard panel.id == opened?.id, panel.scope == scope, panel.results == results else { return }
                    opened = nil
                    submit(submission, scope: scope)
                }
                .background(palette.surface.color)
                .reviewSheetSize(width: 700, height: 600, presenter: presenter)
            }
        }
    }

    @ViewBuilder private func controls(_ scope: EditActionScope, options: EditRecoveryOptions) -> some View {
        if let file {
            if options.undo.contains(file.id) { inverse(scope, .undo, items: [file.id]) }
            if options.redo.contains(file.id) { inverse(scope, .redo, items: [file.id]) }
        } else {
            if let notice = gate.notice(for: scope.key) {
                Button {
                    gate.clear(scope.key)
                    refresh()
                } label: {
                    Label(notice, systemImage: "arrow.clockwise").foregroundStyle(DesktopWarning())
                        .multilineTextAlignment(.trailing).desktopUIFont(.callout)
                }
            }
            ForEach(Array(results.reviews.enumerated()), id: \.element.id) { index, review in
                let number = results.reviews.count > 1 ? " \(index + 1)" : ""
                Button(ccText("Review\(number)…", "复核\(number)…")) {
                    opened = .init(scope: scope, results: results, review: review)
                }
                .desktopLink().accessibilityIdentifier("edit-review-\(review.id)")
            }
            if options.blocked.isEmpty {
                if !options.undo.isEmpty { inverse(scope, .undo, items: options.undo, mixed: options.mixed) }
                if !options.redo.isEmpty { inverse(scope, .redo, items: options.redo, mixed: options.mixed) }
            }
            if !options.blocked.isEmpty || !options.issues.isEmpty {
                Button(issueTitle(options)) {
                    opened = .init(scope: scope, results: results, review: nil)
                }
                .desktopLink().accessibilityIdentifier("edit-issues")
            }
        }
    }

    private func issueTitle(_ options: EditRecoveryOptions) -> String {
        if !options.blocked.isEmpty, !options.undo.isEmpty {
            return ccText("Can undo \(options.undo.count)…", "可撤销 \(options.undo.count) 个文件…")
        }
        if !options.blocked.isEmpty, !options.redo.isEmpty {
            return ccText("Can redo \(options.redo.count)…", "可重做 \(options.redo.count) 个文件…")
        }
        return ccText("Check results…", "核对结果…")
    }

    private func inverse(_ scope: EditActionScope, _ action: ProjectEditDirection,
                         items: [UUID], mixed: Bool = false) -> some View {
        let undo = action == .undo
        let name = undo ? ccText("Undo", "撤销") : ccText("Redo", "重做")
        let title = !mixed ? name : undo ? ccText("Undo remaining edits", "撤销剩余修改") :
            ccText("Redo undone edits", "重做已撤销项")
        let suffix = file.map { "-\($0.id)" } ?? ""
        let subject = file?.name ?? ccText(items.count == 1 ? "1 file" : "\(items.count) files", "\(items.count) 个文件")
        return Button {
            guard let intent = results.reversal(action, items: items) else { refresh(); return }
            submit(intent, scope: scope)
        } label: {
            HStack(spacing: 5) {
                Text(verbatim: title)
                Image(systemName: undo ? "arrow.uturn.backward" : "arrow.uturn.forward").accessibilityHidden(true)
            }.frame(minHeight: 26).contentShape(.rect)
        }
        .accessibilityLabel(Text(verbatim: name + " " + subject))
        .accessibilityHint(Text(verbatim: workspace.deviceLabel(results.target)))
        .accessibilityIdentifier("edit-\(action.rawValue)\(suffix)")
    }

    private func submit(_ submission: EditSubmission, scope: EditActionScope) {
        guard scope == EditActionScope(workspace, results: results),
              let client = try? workspace.authenticated(),
              client.credential?.deviceID == scope.read.session.device, gate.begin(scope.key) else { return }
        Task {
            defer {
                gate.finish(scope.key)
                if workspace.currentWorkspaceID == scope.read.workspaceID,
                   ChatSession(workspace) == scope.read.session { refresh() }
            }
            do {
                try await client.submitEdit(submission, observed: results) {
                    scope == EditActionScope(workspace, results: results)
                }
            } catch {
                guard scope == EditActionScope(workspace, results: results) else { return }
                gate.warn(scope.key, error: error)
            }
        }
    }
}
