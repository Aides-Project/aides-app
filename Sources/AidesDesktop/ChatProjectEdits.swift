import AidesCore
import SwiftUI

/// A message cannot carry a write capability, a path or even the identity of
/// a pending edit. The separate, user-opened sheet addresses the actual run.
struct ChatDiffBlock: View {
    let context: ChatBlockContext
    var body: some View { context.fallback }
}

private struct EditScope: Hashable, Identifiable {
    let session: ChatSession
    let workspaceID: UUID
    let revision: Int
    let chat: UUID
    let run: UUID
    let question: UUID
    let turn: ChatTurnIdentity?
    let area: UUID
    let project: UUID
    let binding: UUID
    let device: UUID
    var id: Self { self }

    @MainActor init?(_ workspace: Workspace, chat: UUID, reply: UUID) {
        guard !workspace.isPreview,
              let owner = workspace.state.chats.first(where: { $0.id == chat && $0.archivedAt == nil }),
              let project = workspace.project(for: owner), let area = project.areaID, owner.areaID == area,
              let binding = project.checkBinding,
              binding.platform == .trustedMac,
              let task = workspace.state.tasks.first(where: { $0.id == reply && $0.chatID == chat }),
              task.isChatReply, task.status == .completed, let question = task.inputMessageID,
              // Both review values identify an edit turn. False also covers
              // completed writes. Legacy manual proposals have no edit marker.
              task.projectEditReview == nil, task.projectEditHistory == nil, task.projectEditAccessNeeded != true,
              let session = ChatSession(workspace), let workspaceID = workspace.currentWorkspaceID,
              let device = workspace.deviceID,
              owner.messages.contains(where: {
                  $0.id == question && $0.isUser && $0.handoff == nil && $0.privateReplyExpiry == nil
              }),
              let answer = owner.messages.first(where: { $0.id == reply }),
              answer.role == .assistant, answer.handoff == nil, answer.privateReplyExpiry == nil
        else { return nil }
        if let turn = answer.turnIdentity {
            guard turn.workspaceID == workspaceID, turn.chatID == chat, turn.areaID == area,
                  turn.projectID == project.id, turn.taskID == reply, turn.originMessageID == question
            else { return nil }
        }
        self.session = session
        self.workspaceID = workspaceID
        self.revision = workspace.state.revision
        self.chat = chat
        self.run = reply
        self.question = question
        self.turn = answer.turnIdentity
        self.area = area
        self.project = project.id
        self.binding = binding.id
        self.device = device
    }
}

struct ChatProjectEditButton: View {
    let workspace: Workspace
    let chat: Chat
    let message: Message
    @ViewState private var opened: EditScope?
    @ViewState private var presenter = WorkspacePresentation()

    private var proposal: EditScope? {
        guard message.privateReplyExpiry == nil, message.handoff == nil, message.role == .assistant,
              chat.archivedAt == nil, let project = chat.projectID,
              let scope = EditScope(workspace, chat: chat.id, reply: message.id),
              scope.project == project, scope.area == chat.areaID, scope.turn == message.turnIdentity else { return nil }
        return scope
    }

    var body: some View {
        if let scope = proposal {
            Button {
                guard proposal == scope else { return }
                opened = scope
            } label: {
                Label(L10n.text("Suggest file changes"), systemImage: "doc.badge.gearshape")
                    .desktopUIFont(.callout).frame(minHeight: 28)
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .accessibilityIdentifier("chat-suggest-file-changes")
            .background { WorkspaceWindowAnchor(owner: presenter).allowsHitTesting(false).accessibilityHidden(true) }
            .sheet(item: $opened) { scope in
                ChatProjectEditSheet(workspace: workspace, scope: scope)
                    .managementSheetSize(ManagementLayout.preferred(presenter.window))
            }
        }
    }
}

extension Chat {
    /// Only the reply paired with this input may supply optional drafts.
    /// Selection of each destination and approval to write remain separate.
    func projectEditDrafts(question: UUID, reply: UUID) -> [String] {
        guard let index = messages.firstIndex(where: { $0.id == question }),
              messages[index].isUser, messages[index].attachments == nil,
              messages[index].privateReplyExpiry == nil, messages[index].handoff == nil,
              messages.indices.contains(index + 1), messages[index + 1].id == reply else { return [] }
        return ProjectEditDrafts.texts(reply: messages[index + 1])
    }
}

private struct ChatProjectEditSheet: View {
    let workspace: Workspace
    let scope: EditScope

    @Environment(\.dismiss) private var dismiss
    @ViewState private var plans: [ProjectEditPlan] = []
    @ViewState private var chains: [ProjectEditChain] = []
    @ViewState private var selected: UUID?
    @ViewState private var busy = false
    @ViewState private var committing = false
    @ViewState private var warning: String?
    @ViewState private var loaded = false
    @ViewState private var active = true
    @ViewState private var generation = 0
    @ViewState private var dirty = false
    @ViewState private var blocked = false
    @ViewState private var pending: Departure?
    @ViewState private var awaitingReceipt: Set<UUID> = []

    private enum Departure: Equatable {
        case close, select(UUID?)
    }

    private func leave(_ destination: Departure, discarding: Bool = false) {
        guard current, !committing, !blocked else { return }
        if dirty && !discarding { pending = destination; return }
        pending = nil
        switch destination {
        case .close: dismiss()
        case .select(let id):
            guard id == nil || plans.contains(where: { $0.id == id && $0.live(at: .now) }) else { return }
            selected = id
        }
    }

    private var current: Bool {
        active && scope == EditScope(workspace, chat: scope.chat, reply: scope.run)
    }

    private var drafts: [String] {
        workspace.state.chats.first(where: { $0.id == scope.chat })?
            .projectEditDrafts(question: scope.question, reply: scope.run) ?? []
    }

    var body: some View {
        let context = ProjectEditContext(
            scope: workspace.state.projects.first { $0.id == scope.project }?.name,
            host: workspace.workspaceHostLabel,
            warning: warning, chains: chains)
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                DesktopSectionHeader(L10n.text("Project file changes"))
                Spacer()
                if busy { ProgressView().controlSize(.small) }
                Button { submit(.refresh) } label: {
                    Label(L10n.text("Refresh"), systemImage: "arrow.clockwise").labelStyle(.iconOnly)
                }
                .buttonStyle(DesktopIconButtonStyle())
                .disabled(busy).keyboardShortcut("r", modifiers: .command)
                .help(L10n.text("Refresh")).accessibilityIdentifier("project-edits-reload")
                Button(L10n.text("Close")) { leave(.close) }.keyboardShortcut(.cancelAction)
                    .disabled(committing || blocked)
            }
            Divider()
            if current && loaded {
                if !plans.isEmpty {
                    let new = DesktopOption<UUID?>(nil, L10n.text("New proposal"))
                    DesktopPicker(L10n.text("Review"), selection: Binding(get: { selected }, set: { leave(.select($0)) }),
                                  options: [new] + plans.reversed().map { plan in
                                      let repeated = plans.contains { $0.id != plan.id && $0.reviewTitle == plan.reviewTitle &&
                                          $0.reviewState == plan.reviewState }
                                      let detail = repeated ? "\(plan.reviewState) (\(plan.id.uuidString.prefix(8)))" : plan.reviewState
                                      return DesktopOption(Optional(plan.id), plan.reviewTitle, detail: detail)
                                  })
                        .disabled(busy)
                }
                if let plan = plans.first(where: { $0.id == selected }) {
                    ChatProjectEditReview(plan: plan, device: workspace.deviceLabel(plan.device),
                        undoable: canUndo(plan), decide: { submit(.decision($0)) },
                        reverse: { submit(.reverse(plan.id)) }, context: context,
                        awaitingReceipt: awaitingReceipt.contains(plan.id))
                        .id(generation.description + plan.id.uuidString)
                        .disabled(busy)
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 12) {
                            context
                            ChatProjectEditProposal(workspace: workspace, project: scope.project, area: scope.area,
                                run: scope.run, binding: scope.binding, device: scope.device,
                                drafts: drafts, preview: { submit(.prepare($0)) })
                        }.frame(maxWidth: .infinity, alignment: .leading).padding(2)
                    }.disabled(busy)
                }
            } else {
                ScrollView { context }
            }
        }
        .privacySensitive().desktopUIFont(.body).buttonStyle(.desktopFlat).padding(16)
        .background { Color.clear.preference(key: SettingsBusyKey.self, value: committing) }
        .managementDraftGuard(dirty: $dirty, blocked: $blocked, pending: $pending) { leave($0, discarding: true) }
        .modalBackdropDismiss(disabled: committing || blocked || pending != nil) { leave(.close) }
        .onAppear { submit(.refresh) }
        .onChange(of: current, initial: true) { _, live in
            if !live { clear(); dismiss() }
        }
        .onDisappear { active = false; clear() }
        .task {
            // These sensitive reviews are deliberately absent from the
            // workspace snapshot. Refresh only while the sheet is open.
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(4)) } catch { return }
                guard current, loaded, !busy, let client = try? workspace.authenticated() else { continue }
                let prior = generation
                do {
                    let history = try await client.projectEditHistory(scope.run)
                    guard current, !busy, prior == generation, !Task.isCancelled else { continue }
                    if history.plans != plans { await apply(history, selecting: selected, prior: prior) }
                } catch {
                    guard current, !busy, prior == generation, !Task.isCancelled else { continue }
                    invalidateReceipts()
                }
            }
        }
        .task {
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                let now = Date.now
                let expired = Set(plans.filter { !$0.live(at: now) }.map(\.id))
                if !expired.isEmpty {
                    plans.removeAll { expired.contains($0.id) }
                    chains.removeAll { chain in chain.steps.contains { expired.contains($0.planID) } }
                    if let selected, expired.contains(selected) {
                        clear()
                        warning = L10n.text("A review expired. Refresh to see available receipts.")
                    }
                }
            }
        }
    }

    private func canUndo(_ plan: ProjectEditPlan) -> Bool {
        let consumed = Set(plans.filter { $0.undoOf == plan.id }.flatMap(\.items).filter {
            [.verified, .unknown, .dispatched].contains($0.status)
        }.map(\.id))
        return plan.undoOf == nil && plan.sequence == 2 &&
            plan.items.contains { $0.status == .verified && !consumed.contains($0.id) }
    }

    private func invalidateReceipts() {
        // A transient read failure must remove sensitive receipts, but must
        // not unmount the unsent proposal editor while its scope is valid.
        let editing = current && loaded && selected == nil && dirty
        clear()
        loaded = editing
        warning = L10n.text("Could not verify project receipts. Refresh before taking further action.")
    }

    private func clear() {
        plans = []
        chains = []
        selected = nil
        loaded = false
        generation += 1
    }

    private enum Action {
        case refresh
        case prepare(ProjectEditDelivery)
        case decision(ProjectEditDecision)
        case reverse(UUID)
    }

    private func submit(_ action: Action) {
        guard current, !busy else { return }
        busy = true
        if case .refresh = action { committing = false } else { committing = true }
        warning = nil
        Task { await request(action) }
    }

    private func request(_ action: Action) async {
        defer { busy = false; committing = false }
        guard current else { clear(); return }
        guard let client = try? workspace.authenticated() else { invalidateReceipts(); return }
        var target = selected
        do {
            switch action {
            case .refresh:
                break
            case .prepare(.native(let choice)):
                guard workspace.isLocalMode, client.endpoint.isLoopback, choice.run == scope.run,
                      choice.device == scope.device, choice.binding == scope.binding else { throw ServerError.invalidAddress }
                let root: URL
                if let host = workspace.previewHost { root = host }
                else { root = URL(fileURLWithPath: try await LocalService.run("workspace-location")) }
                guard current else { return }
                let ticket = try await Task.detached { try choice.stage(in: root) }.value
                guard current else { return }
                target = try await client.prepareProjectEdits(scope.run, request: .init(ticket: ticket)).id
            case .prepare(.references(let proposal)):
                guard proposal.target == workspace.files.board.host, proposal.binding == scope.binding,
                      client.credential?.deviceID == scope.device else { throw ServerError.invalidAddress }
                target = try await client.submitProjectEdits(scope.run, submission: proposal).id
            case .decision(let decision):
                guard selected == decision.id, !awaitingReceipt.contains(decision.id), plans.contains(where: {
                    $0.id == decision.id && $0.fingerprint == decision.fingerprint &&
                        $0.sequence == decision.sequence && $0.live(at: .now)
                }) else { throw ServerError.invalidResponse }
                awaitingReceipt.insert(decision.id)
                target = try await client.decideProjectEdits(scope.run, decision: decision).id
            case .reverse(let id):
                guard selected == id, plans.contains(where: { $0.id == id && canUndo($0) && $0.live(at: .now) })
                else { throw ServerError.invalidResponse }
                target = try await client.undoProjectEdits(scope.run, operation: id).id
            }
        } catch {
            // A lost response can mean the write already committed. Only GET
            // may be retried here, even if the server rejects the first POST.
            if case .decision = action {
                warning = L10n.text("Decision not confirmed. Check the refreshed receipt and actual files before trying again.")
            } else if case .prepare(.references) = action {
                if case ServerError.response(404, _) = error {
                    warning = L10n.text("Update Aides on the workspace host to choose resources from this device.")
                } else {
                    warning = L10n.text("Check the latest receipts. If no preview appeared, verify access and select the files again on the resource Mac.")
                }
            } else {
                warning = L10n.text("Preview unavailable. Check folder access, file names and proposal limits.")
            }
        }
        guard current else { return }
        do {
            let history = try await client.projectEditHistory(scope.run)
            guard current else { return }
            await apply(history, selecting: target)
        } catch {
            invalidateReceipts()
        }
    }

    private func apply(_ history: ProjectEditHistory, selecting target: UUID?, prior: Int? = nil) async {
        let groups = await Task.detached { history.chains }.value
        guard current, prior == nil || (prior == generation && !busy && !Task.isCancelled) else { return }
        let now = Date.now
        let previous = plans.first { $0.id == selected }
        plans = history.plans.filter { $0.run == scope.run && $0.project == scope.project && $0.live(at: now) }
        let visible = Set(plans.map(\.id))
        let received = Set(plans.filter { $0.sequence == 2 }.map(\.id))
        if let target, awaitingReceipt.contains(target), received.contains(target) { warning = nil }
        awaitingReceipt.subtract(received)
        chains = groups.filter { $0.steps.allSatisfy { visible.contains($0.planID) } }
        // A receipt arriving on another client must not replace a draft.
        let focus = prior == nil ? target : selected
        if focus != nil || !loaded {
            selected = plans.first(where: { $0.id == focus })?.id ?? plans.last?.id
        }
        loaded = true
        if prior == nil || previous != plans.first(where: { $0.id == selected }) { generation += 1 }
    }
}

struct ProjectEditContext: View {
    let scope: String?
    let host: String
    let warning: String?
    let chains: [ProjectEditChain]

    @ViewBuilder var target: some View {
        if let scope { Text(verbatim: scope).desktopUIFont(.headline) }
        Text(verbatim: host).desktopUIFont(.callout).foregroundStyle(ReviewSecondary())
    }

    var body: some View {
        target
        if let warning { Text(warning).foregroundStyle(DesktopWarning()) }
        if !chains.isEmpty {
            DisclosureGroup(ccText("Verified file histories (\(chains.count))", "已核验的文件历史（\(chains.count)）")) {
                VStack(alignment: .leading, spacing: 6) {
                    Text(L10n.text("Only verified consecutive changes are combined. Unproven links appear separately."))
                        .foregroundStyle(ReviewSecondary())
                    ForEach(chains) { chain in
                        Text(verbatim: ProjectLineDiff.visible(chain.name) +
                             "   +\(chain.additions)  −\(chain.deletions)")
                            .desktopCodeFont()
                        Text(verbatim: chain.steps.map { String($0.planID.uuidString.prefix(8)) }
                                .joined(separator: " → ")).desktopUIFont(.caption)
                    }
                    if chains.contains(where: \.replacedRange) {
                        Text(L10n.text("Large changes count the entire range between matching ends as replaced."))
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }
}

extension ProjectEditPlan {
    fileprivate func live(at now: Date) -> Bool {
        recoveryExpires > now && (sequence == 2 || (sequence == 1 && expires > now))
    }

    var reviewState: String {
        if sequence == 1 {
            return undoOf == nil ? L10n.text("Preview") : ccText("Undo preview", "撤销预览")
        }
        if hasUnknownOutcome { return L10n.text("Unknown result") }
        return undoOf == nil ? L10n.text("Receipt") : ccText("Undo receipt", "撤销回执")
    }

    var reviewTitle: String {
        guard let name = items.first?.name else { return L10n.text("File changes") }
        let file = ProjectLineDiff.visible(name)
        return items.count == 1 ? file : "\(file) +\(items.count - 1)"
    }

    var hasUnknownOutcome: Bool {
        items.contains { $0.status == .unknown || $0.status == .dispatched }
    }
}
