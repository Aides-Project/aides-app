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
    let area: UUID
    let project: UUID
    let binding: UUID
    let device: UUID
    var id: Self { self }

    @MainActor init?(_ workspace: Workspace, chat: UUID, reply: UUID) {
        guard let session = ChatSession(workspace), !workspace.isPreview,
              let workspaceID = workspace.currentWorkspaceID, let device = workspace.deviceID,
              let owner = workspace.state.chats.first(where: { $0.id == chat && $0.archivedAt == nil }),
              let project = workspace.project(for: owner), let area = project.areaID, owner.areaID == area,
              let binding = project.checkBinding,
              binding.platform == .trustedMac,
              let task = workspace.state.tasks.first(where: { $0.id == reply && $0.chatID == chat }),
              task.isChatReply, task.status == .completed, let question = task.inputMessageID,
              owner.messages.contains(where: { $0.id == reply && $0.role == .assistant && $0.privateReplyExpiry == nil })
        else { return nil }
        self.session = session
        self.workspaceID = workspaceID
        self.revision = workspace.state.revision
        self.chat = chat
        self.run = reply
        self.question = question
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

    var body: some View {
        if message.privateReplyExpiry == nil, chat.archivedAt == nil, message.role == .assistant,
           chat.projectID != nil, workspace.project(for: chat)?.checkBinding?.platform == .trustedMac {
            Button {
                opened = EditScope(workspace, chat: chat.id, reply: message.id)
            } label: {
                Label(L10n.text("Suggest file changes"), systemImage: "doc.badge.gearshape")
                    .desktopUIFont(.callout).frame(minHeight: 28)
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .accessibilityIdentifier("chat-suggest-file-changes")
            .disabled(workspace.isPreview || !workspace.isConnected || workspace.isConnectionBusy ||
                      !workspace.state.tasks.contains { $0.id == message.id && $0.chatID == chat.id &&
                          $0.isChatReply && $0.status == .completed && $0.inputMessageID != nil })
            .sheet(item: $opened) { scope in
                ChatProjectEditSheet(workspace: workspace, scope: scope)
                    .presentationSizing(.fitted)
            }
        }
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
    @ViewState private var warning: String?
    @ViewState private var loaded = false
    @ViewState private var active = true
    @ViewState private var generation = 0

    private var current: Bool {
        active && scope == EditScope(workspace, chat: scope.chat, reply: scope.run)
    }

    private var drafts: [String] {
        guard let owner = workspace.state.chats.first(where: { $0.id == scope.chat }),
              let input = owner.messages.first(where: { $0.id == scope.question && $0.isUser }),
              let reply = owner.messages.first(where: { $0.id == scope.run }) else { return [] }
        return ProjectEditDrafts.texts(question: input.text, reply: reply)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(L10n.text("Project file changes")).desktopUIFont(.title3, weight: .semibold)
                Spacer()
                if busy { ProgressView().controlSize(.small) }
                Button(L10n.text("Refresh")) { submit(.refresh) }
                    .disabled(busy).keyboardShortcut("r", modifiers: .command)
                Button(L10n.text("Close")) { dismiss() }.keyboardShortcut(.cancelAction)
            }
            if let project = workspace.state.projects.first(where: { $0.id == scope.project }) {
                Text(verbatim: project.name + " · " + workspace.workspaceHostLabel)
                    .foregroundStyle(.secondary)
            }
            if let warning {
                Text(warning).foregroundStyle(DesktopWarning()).fixedSize(horizontal: false, vertical: true)
            }
            if current && loaded {
                if !plans.isEmpty {
                    if !chains.isEmpty {
                        DisclosureGroup(L10n.text("Verified file histories · \(chains.count)")) {
                            ScrollView {
                                VStack(alignment: .leading, spacing: 6) {
                                    Text(L10n.text("Only verified consecutive changes are combined. Unproven links appear separately."))
                                        .foregroundStyle(.secondary)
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
                            }.frame(maxHeight: 135)
                        }
                    }
                    Picker(L10n.text("Review"), selection: $selected) {
                        Text(L10n.text("New proposal")).tag(nil as UUID?)
                        ForEach(plans.reversed()) { plan in
                            Text(plan.reviewTitle).tag(Optional(plan.id))
                        }
                    }.desktopSelectionControl().disabled(busy)
                }
                if let plan = plans.first(where: { $0.id == selected }) {
                    ChatProjectEditReview(plan: plan, device: workspace.deviceLabel(plan.device),
                        undoable: canUndo(plan), decide: { submit(.decision($0)) },
                        reverse: { submit(.reverse(plan.id)) })
                        .id(generation.description + plan.id.uuidString)
                        .disabled(busy)
                } else {
                    ScrollView {
                        ChatProjectEditProposal(workspace: workspace, project: scope.project, area: scope.area,
                            run: scope.run, binding: scope.binding, device: scope.device,
                            drafts: drafts, preview: { submit(.prepare($0)) })
                            .frame(maxWidth: .infinity, alignment: .leading).padding(2)
                    }.disabled(busy)
                }
            } else {
                Spacer()
            }
        }
        .privacySensitive().desktopUIFont(.body).padding(20)
        .frame(minWidth: 440, idealWidth: 740, maxWidth: 1200, minHeight: 350, idealHeight: 580, maxHeight: 960)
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
                    clear()
                    warning = L10n.text("Could not verify project receipts. Refresh before taking further action.")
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
        warning = nil
        Task { await request(action) }
    }

    private func request(_ action: Action) async {
        defer { busy = false }
        guard current, let client = try? workspace.authenticated() else { clear(); return }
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
                guard selected == decision.id, plans.contains(where: {
                    $0.id == decision.id && $0.fingerprint == decision.fingerprint &&
                        $0.sequence == decision.sequence && $0.live(at: .now)
                }) else { throw ServerError.invalidResponse }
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
            clear()
            warning = L10n.text("Could not verify project receipts. Refresh before taking further action.")
        }
    }

    private func apply(_ history: ProjectEditHistory, selecting target: UUID?, prior: Int? = nil) async {
        let groups = await Task.detached { history.chains }.value
        guard current, prior == nil || (prior == generation && !busy && !Task.isCancelled) else { return }
        let now = Date.now
        let previous = plans.first { $0.id == selected }
        plans = history.plans.filter { $0.run == scope.run && $0.project == scope.project && $0.live(at: now) }
        let visible = Set(plans.map(\.id))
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

private extension ProjectEditPlan {
    func live(at now: Date) -> Bool {
        recoveryExpires > now && (sequence == 2 || (sequence == 1 && expires > now))
    }

    var reviewTitle: String {
        let key = String(id.uuidString.prefix(8))
        let kind = undoOf == nil ? L10n.text("File changes") : L10n.text("Undo changes")
        let status = sequence == 1 ? L10n.text("Preview") : L10n.text("Receipt")
        return [kind, key, status].joined(separator: " · ")
    }
}
