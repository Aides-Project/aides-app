import AidesCore
import SwiftUI

private let editRefresh = Notification.Name("Aides.projectEditResultChanged")

struct ChatProjectEditSummary: View {
    let workspace: Workspace
    let run: UUID
    let turn: ChatTurnIdentity?
    let chatID: UUID?

    init(workspace: Workspace, chat: Chat, message: Message) {
        self.workspace = workspace
        run = message.id
        turn = message.turnIdentity
        chatID = message.turnIdentity != nil && message.role == .assistant && message.handoff == nil &&
            message.privateReplyExpiry == nil ? chat.id : nil
    }

    init(workspace: Workspace, task: RunSummary) {
        self.workspace = workspace
        run = task.id
        turn = nil
        chatID = task.chatID
    }

    var body: some View {
        if let scope = EditReadScope(workspace, run: run, turn: turn), scope.chat == chatID {
            EditResultReader(workspace: workspace, scope: scope).id(scope)
        }
    }
}

private struct EditResultReader: View {
    let workspace: Workspace
    let scope: EditReadScope
    @ViewState private var disclosure = EditDisclosure()
    @ViewState private var result: ProjectEditResults?
    @ViewState private var loaded: Int?
    @ViewState private var failed = false
    @ViewState private var reload = 0
    @ViewState private var empty = false

    private struct Request: Equatable {
        let revision: Int
        let reload: Int
    }
    private var request: Request { .init(revision: workspace.state.revision, reload: reload) }

    private var task: RunSummary? { workspace.state.tasks.first { $0.id == scope.run } }

    private var interruption: EditInterruption? {
        guard let task else { return nil }
        let event = workspace.taskProgress?[scope.run]
        let matches = event?.belongs(to: task, workspace: scope.workspaceID, origin: scope.origin) == true
        return task.editInterruption(event: matches ? event : nil)
    }

    var body: some View {
        let key = request
        let pause = interruption
        let issue = task?.projectEditPlanningIssue
        let cancel = scope.awaiting || (pause != nil && task?.status == .waiting)
        VStack(alignment: .leading, spacing: 6) {
            if let guidance = pause?.guidance ?? issue.map({ L10n.error($0.rawValue) }) {
                Text(guidance)
                    .accessibilityIdentifier(issue == nil ? "project-edit-interruption" : "project-edit-planning-issue")
            }
            if loaded == key.revision, let result {
                let reading = EditReading(result.files)
                if !reading.files.isEmpty {
                    EditSummaryCard(workspace: workspace, results: result, reading: reading, archived: scope.archived,
                                    disclosure: $disclosure, refresh: refresh)
                }
            } else if failed || (empty && (scope.awaiting || (pause != nil && issue == nil))) {
                Text(ccText("Can’t verify these changes. Check the target Mac and project access.",
                            "暂时无法核实更改，请检查目标设备和项目授权。"))
                    .foregroundStyle(DesktopWarning())
                Button(ccText("Check again", "重新核对"), action: refresh).desktopLink()
                    .accessibilityIdentifier("project-edit-recheck")
            } else if scope.awaiting {
                ProgressView(ccText("Checking the requested changes", "正在核对待确认的更改")).controlSize(.small)
            }
            if cancel && !scope.archived {
                if !scope.awaiting {
                    Text(ccText("Canceling stops the remaining steps and keeps any changes already made.",
                                "取消只会停止后续步骤，已写入的更改会保留。"))
                }
                Button(L10n.text("Cancel run")) {
                    Task {
                        guard key == request, EditReadScope(workspace, run: scope.run) == scope,
                              task?.status == .waiting, pause == interruption else { return }
                        await workspace.cancel(scope.run)
                    }
                }.desktopLink().disabled(workspace.isWorking)
                    .accessibilityIdentifier("project-edit-cancel")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .privacySensitive()
        .onReceive(NotificationCenter.default.publisher(for: editRefresh)) { note in
            guard note.object as? UUID == scope.run else { return }
            loaded = nil
            reload += 1
        }
        .task(id: key) { await read(key) }
        .onDisappear { result = nil; loaded = nil; disclosure = EditDisclosure() }
    }

    private func refresh() {
        NotificationCenter.default.post(name: editRefresh, object: scope.run)
    }

    private func read(_ key: Request) async {
        failed = false
        empty = false
        do {
            let client = try workspace.authenticated()
            let next = try await client.editResults(scope.run)
            guard !Task.isCancelled, key == request,
                  EditReadScope(workspace, run: scope.run, turn: scope.turn) == scope else { return }
            guard scope.matches(next) else { throw ServerError.invalidResponse }
            if result?.binding != next.binding || result?.target != next.target {
                disclosure = EditDisclosure()
                let reading = EditReading(next.files)
                if reading.directoryOnly && !reading.fullyUndone { disclosure.toggleAll(reading) }
            } else if result?.revision != next.revision {
                disclosure.reconcile(EditReading(next.files))
            }
            result = next
            loaded = key.revision
            // Authorization changes arrive through the workspace revision.
            // Recovery and approval deadlines can elapse with no revision.
            let deadlines = next.files.compactMap(\.expires) + next.reviews.map(\.expires)
            if let expiry = deadlines.filter({ $0 > .now }).min() {
                try await Task.sleep(for: .seconds(max(0, expiry.timeIntervalSinceNow) + 0.3))
                if key == request, !Task.isCancelled { loaded = nil; reload += 1 }
            }
        } catch {
            guard !Task.isCancelled, key == request else { return }
            let prior = result != nil
            result = nil
            loaded = nil
            disclosure = EditDisclosure()
            if case ServerError.response(let status, _) = error, [404, 426].contains(status), !prior {
                empty = true
            } else {
                failed = true
            }
        }
    }
}

private struct EditSummaryCard: View {
    let workspace: Workspace
    let results: ProjectEditResults
    let reading: EditReading
    let archived: Bool
    @Binding var disclosure: EditDisclosure
    let refresh: () -> Void
    @Environment(\.desktopPalette) private var palette
    @Environment(\.desktopTypography) private var type
    @Environment(\.displayScale) private var displayScale
    @Environment(\.holdReadingPosition) private var holdPosition
    private var scale: CGFloat { ChatReadingMetrics(type).scale }
    private var border: CGFloat { 1 / max(1, displayScale) }
    private var gutter: CGFloat { 14 * scale }
    private var all: Bool { disclosure.all(reading) }

    var body: some View {
        let visible = disclosure.visible(reading)
        let frame = RoundedRectangle(cornerRadius: 12, style: .continuous)
        VStack(alignment: .leading, spacing: 0) {
            header
            if !visible.isEmpty {
                Rectangle().fill(palette.edge.color).frame(height: border).padding(.bottom, 3 * scale)
                if reading.unknown > 0 || reading.conflicts > 0 {
                    HStack {
                        if reading.conflicts > 0 {
                            Text(ccText("\(reading.conflicts) changed since this edit",
                                        "\(reading.conflicts) 项有后续修改"))
                        }
                        Button(ccText("Check again", "重新核对"), action: refresh).desktopLink()
                    }.foregroundStyle(DesktopWarning()).padding(.horizontal, gutter).padding(.vertical, 5)
                }
                ForEach(visible) { file in
                    row(file)
                }
                if reading.files.count > 3 { more }
            }
        }
        .padding(.bottom, visible.isEmpty ? 0 : 4 * scale)
        .font(.system(size: 15.4 * scale, weight: .regular))
        .foregroundStyle(palette.text.color)
        .buttonStyle(.plain)
        .background(palette.surface.mix(palette.shade, 0.17).color, in: frame)
        .overlay(frame.strokeBorder(palette.edge.color, lineWidth: border).allowsHitTesting(false))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("chat-project-edits")
        .preference(key: ChatOpenBlockKey.self, value: disclosure.more || !disclosure.expanded.isEmpty)
    }

    private var header: some View {
        EditHeaderLayout(gap: 10 * scale) {
            HStack(spacing: 11 * scale) {
                Image(systemName: reading.directoryOnly ? "folder" : "doc.text")
                    .font(.system(size: 21 * scale, weight: .regular))
                    .foregroundStyle(DesktopSecondary())
                    .frame(width: 40 * scale, height: 40 * scale)
                    .background(palette.shade.color, in: .rect(cornerRadius: 11 * scale))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2 * scale) {
                    Text(reading.title).fontWeight(.medium).accessibilityAddTraits(.isHeader)
                    if let totals = reading.totals {
                        counts(totals.added, totals.removed)
                    } else if reading.active > 0 {
                        Text(ccText("Exact line counts unavailable", "无法精确统计行数"))
                            .foregroundStyle(DesktopSecondary()).desktopUIFont(.callout)
                    }
                    if results.target != workspace.deviceID || reading.pending > 0 {
                        Text(verbatim: workspace.deviceLabel(results.target)).desktopUIFont(.callout)
                            .foregroundStyle(DesktopSecondary())
                    }
                }
            }
            EditHeaderLayout(gap: 9 * scale, compact: true) {
                actions(nil)
                Button {
                    holdPosition?()
                    disclosure.toggleAll(reading)
                } label: {
                    Text(all ? ccText("Collapse changes", "收起更改") : ccText("View changes", "查看更改"))
                        .padding(.horizontal, 12 * scale).padding(.vertical, 5 * scale)
                        .overlay(Capsule().strokeBorder(palette.edge.color, lineWidth: border))
                        .contentShape(.capsule)
                }
                .accessibilityIdentifier("edit-view-all")
            }
            .font(.system(size: 14.2 * scale))
        }
        .padding(.horizontal, gutter).padding(.vertical, 13.5 * scale)
    }

    private func counts(_ added: Int, _ removed: Int) -> some View {
        HStack(spacing: 6 * scale) {
            Text(verbatim: "+\(added)").foregroundStyle(palette.addition)
            Text(verbatim: "−\(removed)").foregroundStyle(palette.deletion)
        }
        .font(.system(size: 14.6 * scale).monospacedDigit()).fixedSize()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(ccText("\(added) lines added, \(removed) lines removed", "新增 \(added) 行，删除 \(removed) 行"))
    }

    private func actions(_ file: ProjectEditFile?) -> some View {
        VStack(alignment: .trailing, spacing: 4) {
            if !archived {
                ChatProjectEditActions(workspace: workspace, results: results, file: file, refresh: refresh)
            }
        }
    }

    private func row(_ file: ProjectEditFile) -> some View {
        let open = disclosure.expanded.contains(file.id)
        let kind = EditReading.kind(file)
        let status = EditReading.status(file)
        return VStack(alignment: .leading, spacing: 0) {
            Button {
                holdPosition?()
                disclosure.toggle(file.id)
            } label: {
                HStack(alignment: .firstTextBaseline, spacing: 11 * scale) {
                    if file.directoryPaths != nil {
                        Image(systemName: "folder").foregroundStyle(DesktopSecondary()).accessibilityHidden(true)
                    }
                    VStack(alignment: .leading, spacing: 3) {
                        if file.directoryPaths != nil, open {
                            Text(ccText("Folder paths", "文件夹路径"))
                        } else {
                            path(file.name)
                        }
                        if let destination = file.destination {
                            HStack(alignment: .firstTextBaseline) { Text("→"); path(destination) }
                        }
                        if let status {
                            Text(status).foregroundStyle(DesktopSecondary()).desktopUIFont(.callout)
                        }
                    }
                    Spacer(minLength: 0)
                    if file.status == .verified, let added = file.added, let removed = file.removed {
                        counts(added, removed)
                    }
                }
                .multilineTextAlignment(.leading)
                .padding(.horizontal, gutter).padding(.vertical, 6.5 * scale)
                .frame(minHeight: 35 * scale).contentShape(.rect)
            }
            .background(open ? palette.hover.background : Color.clear, in: .rect)
            .accessibilityIdentifier("edit-file-\(file.id)")
            .accessibilityValue(open ? ccText("Expanded", "已展开") : ccText("Collapsed", "已收起"))
            .accessibilityHint(kind)
            if open, let paths = file.directoryPaths {
                ChatProjectEditDirectory(paths: paths).padding(.horizontal, gutter)
                if reading.files.count > 1 {
                    actions(file).padding(.horizontal, gutter)
                }
            }
            if open, file.directoryPaths == nil {
                EditHeaderLayout(gap: 6 * scale) {
                    Text(kind).foregroundStyle(DesktopSecondary())
                    actions(file)
                }
                .font(.system(size: 14.2 * scale)).padding(.horizontal, gutter).padding(.vertical, 6)
                if file.status == .unknown {
                    ChatProjectEditOriginal(workspace: workspace, results: results, file: file, refresh: refresh)
                }
                if EditReading.offersDiff(file) {
                    ChatProjectEditDiff(workspace: workspace, results: results, file: file, refresh: refresh)
                        .id(results.revision)
                }
            }
        }
    }

    private func path(_ name: String) -> Text {
        guard let slash = name.lastIndex(of: "/") else { return Text(verbatim: name) }
        var path = AttributedString(String(name[...slash]))
        path.foregroundColor = palette.secondary.color
        path += AttributedString(String(name[name.index(after: slash)...]))
        return Text(path)
    }

    private var more: some View {
        let count = reading.files.count - 3
        let title: String
        if reading.hasDirectories {
            title = disclosure.more ? ccText("Show fewer", "收起其余项") :
                ccText(count == 1 ? "Show 1 more item" : "Show \(count) more items", "展开其余 \(count) 项")
        } else {
            title = disclosure.more ? ccText("Show fewer files", "收起其余文件") :
                ccText(count == 1 ? "Show 1 more file" : "Show \(count) more files", "展开其余 \(count) 个文件")
        }
        return Button {
            holdPosition?()
            disclosure.toggleMore(reading)
        } label: {
            HStack(spacing: 5 * scale) {
                Text(title)
                Image(systemName: disclosure.more ? "chevron.up" : "chevron.down")
                    .font(.system(size: 11 * scale)).accessibilityHidden(true)
            }
            .padding(.horizontal, gutter).padding(.vertical, 7 * scale)
            .frame(maxWidth: .infinity, alignment: .leading).contentShape(.rect)
        }.accessibilityIdentifier("edit-more")
    }
}

/// A single set of live controls even when the window resizes with an open
/// approval sheet. Put actions on their own line before compressing labels.
private struct EditHeaderLayout: Layout {
    let gap: CGFloat
    var compact = false

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        arrange(subviews, width: proposal.width, at: nil)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        _ = arrange(subviews, width: bounds.width, at: bounds.origin)
    }

    private func arrange(_ views: Subviews, width: CGFloat?, at origin: CGPoint?) -> CGSize {
        guard views.count == 2 else { return .zero }
        let ideal = views[0].sizeThatFits(.unspecified).width + gap + views[1].sizeThatFits(.unspecified).width
        let w = width.flatMap { $0.isFinite ? $0 : nil } ?? ideal
        let proposal = ProposedViewSize(width: w, height: nil)
        let a = views[0].sizeThatFits(proposal)
        let b = views[1].sizeThatFits(proposal)
        let wrap = ideal > w + 0.5 && min(a.height, b.height) > 0
        let h = wrap ? a.height + gap + b.height : max(a.height, b.height)
        if let origin {
            views[0].place(at: .init(x: origin.x, y: origin.y + (wrap ? 0 : (h - a.height) / 2)), proposal: proposal)
            views[1].place(at: .init(x: origin.x + w - b.width, y: origin.y + (wrap ? h - b.height : (h - b.height) / 2)),
                           proposal: proposal)
        }
        return .init(width: compact ? min(w, ideal) : w, height: h)
    }
}
