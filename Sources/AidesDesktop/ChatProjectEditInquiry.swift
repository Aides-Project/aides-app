import AidesCore
import SwiftUI

extension ProjectEditResults {
    func validateInquiry(turn: ChatTurnIdentity, source: UUID, now: Date = .now) throws {
        guard source != turn.taskID, run == source, chat == turn.chatID, project == turn.projectID,
              area == turn.areaID, revision > 0, reviews.isEmpty,
              Set(files.map(\.id)).count == files.count else { throw ServerError.invalidResponse }
        try validateDirectoryEdits()
        var previous = 0
        for file in files {
            guard file.order > previous, file.status == .verified, file.reason == nil,
                  file.action == .apply, !file.canUndo, !file.canRedo, (file.expires ?? .distantPast) > now,
                  (file.destination != nil) == (file.kind == .move),
                  [file.added, file.removed].compactMap({ $0 }).allSatisfy({ (0...ProjectEditBudget.hardFileBytes).contains($0) })
            else { throw ServerError.invalidResponse }
            _ = try ProjectRelativePath(file.name)
            if let destination = file.destination { _ = try ProjectRelativePath(destination) }
            previous = file.order
        }
    }
}

/// A live, read-only list from the original execution device. Do not forward
/// the original edit controls or request diff pages, files or recovery copies.
struct ChatProjectEditInquiry: View {
    let workspace: Workspace
    let turn: ChatTurnIdentity
    let source: UUID
    @ViewState private var more = false

    struct Scope: Hashable {
        let turn: ChatTurnIdentity
        let prior: EditReadScope
        let revision: Int

        @MainActor init?(_ workspace: Workspace, turn: ChatTurnIdentity, source: UUID) {
            guard source != turn.taskID, let prior = EditReadScope(workspace, run: source),
                  prior.workspaceID == turn.workspaceID, prior.chat == turn.chatID,
                  prior.project == turn.projectID, prior.area == turn.areaID,
                  let task = workspace.state.tasks.first(where: { $0.id == turn.taskID && $0.isChatReply }),
                  task.chatID == prior.chat, task.inputMessageID == turn.originMessageID,
                  task.projectEditHistory == source, task.status == .completed,
                  let chat = workspace.state.chats.first(where: { $0.id == prior.chat }),
                  let start = chat.messages.firstIndex(where: { $0.id == prior.origin }),
                  let question = chat.messages.firstIndex(where: {
                      $0.id == turn.originMessageID && $0.isUser && $0.privateReplyExpiry == nil && $0.handoff == nil
                  }), start < question, chat.messages.dropFirst(question + 1).contains(where: {
                      $0.id == turn.taskID && $0.turnIdentity == turn && $0.role == .assistant &&
                          $0.privateReplyExpiry == nil && $0.handoff == nil
                  }) else { return nil }
            self.prior = prior
            self.turn = turn
            revision = workspace.state.revision
        }
    }

    var body: some View {
        if let scope = Scope(workspace, turn: turn, source: source) {
            InquiryRows(workspace: workspace, scope: scope, more: $more).id(scope)
        } else {
            Text(ccText("Can’t access the original record. Check the workspace connection and project access.",
                        "暂时无法读取原始记录，请检查工作区连接和项目权限。"))
                .foregroundStyle(DesktopSecondary())
        }
    }
}

private struct InquiryRows: View {
    let workspace: Workspace
    let scope: ChatProjectEditInquiry.Scope
    @ViewState private var reading: EditReading?
    @ViewState private var failed = false
    @ViewState private var reload = 0
    @Binding var more: Bool
    @Environment(\.holdReadingPosition) private var holdPosition
    @Environment(\.desktopTypography) private var type

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let reading, !reading.files.isEmpty {
                Text(reading.title).fontWeight(.medium).accessibilityAddTraits(.isHeader)
                ForEach(reading.files.prefix(more ? reading.files.count : 3)) { file in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(EditReading.kind(file)).foregroundStyle(DesktopSecondary())
                        VStack(alignment: .leading, spacing: 3) {
                            Text(verbatim: file.directoryPaths?.joined(separator: "\n") ?? file.name)
                            if let target = file.destination { Text(verbatim: "→ " + target) }
                            if file.undone {
                                Text(ccText("Undone", "已撤销")).foregroundStyle(DesktopSecondary())
                            }
                        }
                    }
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityElement(children: .combine)
                }
                if reading.files.count > 3 {
                    let count = reading.files.count - 3
                    Button(more ? ccText("Show fewer", "收起其余项") :
                        ccText(count == 1 ? "Show 1 more item" : "Show \(count) more items", "展开其余 \(count) 项")) {
                        holdPosition?()
                        more.toggle()
                    }.desktopLink()
                }
            } else if failed {
                Text(ccText("Can’t verify the record. It may have expired. Check project access and the target device.",
                            "暂时无法核实记录。记录可能已过期，请检查项目权限与目标设备。"))
                Button(ccText("Check again", "重新核对")) { reload += 1 }.desktopLink()
            } else if reading != nil {
                Text(ccText("No verified changes are available for that request.", "该次请求暂无可查看的已核验更改。"))
            } else {
                ProgressView(ccText("Checking edit records", "正在核对编辑记录")).controlSize(.small)
            }
        }
        .font(.system(size: 15.4 * ChatReadingMetrics(type).scale))
        .frame(maxWidth: .infinity, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .textSelection(.enabled)
        .privacySensitive()
        .preference(key: ChatOpenBlockKey.self, value: more && (reading?.files.count ?? 0) > 3)
        .accessibilityIdentifier("chat-project-edit-history")
        .task(id: reload) { await read() }
        .onDisappear { reading = nil }
    }

    private func read() async {
        reading = nil
        failed = false
        do {
            let result: ProjectEditResults = try await workspace.authenticated().get(
                ["tasks", scope.turn.taskID.uuidString, "edit-results", "history"])
            guard !Task.isCancelled,
                  ChatProjectEditInquiry.Scope(workspace, turn: scope.turn, source: scope.prior.run) == scope else { return }
            try result.validateInquiry(turn: scope.turn, source: scope.prior.run)
            reading = EditReading(result.files)
            if let deadline = result.files.compactMap(\.expires).min() {
                try await Task.sleep(for: .seconds(max(0, deadline.timeIntervalSinceNow)))
                if !Task.isCancelled { reading = nil; reload += 1 }
            }
        } catch {
            guard !Task.isCancelled else { return }
            reading = nil
            failed = true
        }
    }
}
