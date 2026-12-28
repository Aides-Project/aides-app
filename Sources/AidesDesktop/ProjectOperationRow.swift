import AidesCore
import SwiftUI

struct ProjectOperationRow: View {
    @Environment(\.homeReview) private var homeReview
    let workspace: Workspace
    let task: RunSummary
    let origin: UUID
    let event: TaskProgress?
    let archived: Bool
    var turn: ChatTurnIdentity? = nil
    @ViewState private var opened: Opening?
    @ViewState private var loaded: Load?
    @ViewState private var refresh = 0
    @ViewState private var sending = false
    @ViewState private var map: ChatMapCard?

    struct Key: Equatable {
        let run: UUID
        let origin: UUID
        let workspace: UUID?
        let chat: UUID
        let archived: Bool
        var revision: Int
        let session: ChatSession
        let status: WorkStatus
        let updated: Date
        let sequence: Int?
        let attemptID: UUID?
        let binding: UUID?
        let approval: UUID?
        let refresh: Int
    }

    /// Only the disclosure can survive an unrelated revision. Fetches and
    /// actions still require the entire current key, including its revision.
    struct Opening {
        struct Identity: Equatable {
            let id: UUID
            let fingerprint: String
            let sequence: Int
            let expires: Date

            init?(_ details: OperationDetails, at date: Date) {
                guard details.control(at: date) == .review, let sequence = details.sequence else { return nil }
                self.sequence = sequence
                if let row = details.componentReview,
                   let id = row["operationID"]?.stringValue.flatMap(UUID.init(uuidString:)),
                   let digest = row["digest"]?.stringValue, let deadline = details.componentDeadline {
                    self.id = id
                    fingerprint = digest
                    expires = deadline
                } else if let entry = details.entries.last, let deadline = entry.expires {
                    id = entry.id
                    fingerprint = entry.fingerprint
                    expires = deadline
                } else { return nil }
            }
        }

        var key: Key
        var receipt: UUID?
        var review: Identity?

        func expanded(for live: Key?, at date: Date) -> Bool {
            guard var live else { return false }
            if live == key { return true }
            guard key.status == .waiting, !key.archived, live.revision > key.revision,
                  (review?.expires ?? .distantFuture) > date,
                  review != nil || receipt != nil || (key.attemptID != nil && key.sequence != nil)
            else { return false }
            live.revision = key.revision
            return live == key
        }

        func accepting(_ details: OperationDetails, for live: Key, at date: Date) -> Self? {
            guard expanded(for: live, at: date) else { return nil }
            let fresh = Identity(details, at: date)
            if let receipt, details.componentReview == nil || receipt != fresh?.id { return nil }
            if let review, review != fresh { return nil }
            if live != key && fresh == nil { return nil }
            return Self(key: live, receipt: receipt, review: fresh)
        }
    }

    private struct Load {
        let key: Key
        var details: OperationDetails?
        var failure: String?
        var expanded: Bool = false
    }

    private var key: Key? {
        guard let session = ChatSession(workspace),
              let chat = workspace.state.chats.first(where: { $0.id == task.chatID }) else { return nil }
        guard task.isReply(in: chat.id, to: origin),
              chat.messages.contains(where: { $0.id == origin && $0.role == .user }) else { return nil }
        if let turn {
            guard turn.workspaceID == workspace.currentWorkspaceID, turn.chatID == chat.id,
                  turn.taskID == task.id, turn.originMessageID == origin, event?.isResult(for: turn) == true,
                  chat.messages.contains(where: { $0.id == task.id && $0.turnIdentity == turn }) else { return nil }
        }
        return Key(run: task.id, origin: origin, workspace: workspace.currentWorkspaceID,
                   chat: chat.id, archived: archived, revision: workspace.state.revision,
                   session: session, status: task.status,
                   updated: task.updatedAt, sequence: event?.sequence, attemptID: event?.attemptID,
                   binding: workspace.project(for: chat)?.checkBinding?.id,
                   approval: chat.approval?.version, refresh: refresh)
    }

    private struct Fetch: Equatable {
        let key: Key
        let expanded: Bool
        let receipt: UUID?
    }

    private func detailTitle(expanded: Bool) -> String {
        if task.status == .waiting && !expanded { return L10n.text("Review task details…") }
        return L10n.text("Task operation details")
    }

    var body: some View {
        let expanded = opened?.expanded(for: key, at: .now) == true
        // Task details and command output have independent disclosures.
        // Neither opening a plan nor reviewing an approval requests the logs.
        let fetchPlan = workspace.replyOrigins?[task.id] == origin || task.status == .waiting ||
            task.status == .failed || event?.operation == .validate
        let request = expanded || fetchPlan ? key.map {
            Fetch(key: $0, expanded: expanded, receipt: expanded ? opened?.receipt : nil)
        } : nil
        let plan = loaded?.key == request?.key && loaded?.expanded == expanded ? loaded?.details?.plan : nil
        VStack(alignment: .leading, spacing: 8) {
            if let plan {
                TaskOperationPlan(plan: plan)
                if !archived {
                    ForEach(plan.steps) { step in
                        if step.action == .validate,
                           step.status == .verified || step.status == .failed || step.status == .unknown {
                            ChatCommandProgress(workspace: workspace, task: task, plan: plan, step: step)
                        }
                    }
                }
            } else if !archived, task.status.isTerminal, let request,
                      let loaded, loaded.key == request.key, loaded.expanded == expanded,
                      let details = loaded.details, details.entries.isEmpty, let sequence = details.sequence,
                      let event, event.sequence == sequence, event.belongs(to: task, workspace: workspace.currentWorkspaceID,
                                                                        origin: origin),
                      details.decisionStatus != nil {
                ChatTerminalProgress(workspace: workspace, task: task, event: event)
            }
            Button {
                opened = expanded ? nil : key.map { Opening(key: $0) }
            } label: {
                Label(detailTitle(expanded: expanded),
                      systemImage: expanded ? "chevron.down" : "chevron.right")
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("review-task-operation")
            .disabled(key == nil)
            if let request {
                if let loaded, loaded.key == request.key, loaded.expanded == expanded {
                    if let details = loaded.details {
                        DecisionLabels(lines: details.devices.labels(in: workspace, reviewing: expanded && task.status == .waiting))
                        if details.plan == nil, let status = details.displayStatus {
                            Text(status).fontWeight(.medium)
                        }
                        if expanded {
                            entries(details)
                            if let map, !archived, task.status == .completed,
                               workspace.state.devices.contains(where: { $0.id == map.device }) {
                                ChatMapSurface(card:map,device:workspace.deviceLabel(map.device))
                            }
                        }
                    } else if let failure = loaded.failure {
                        Text(failure)
                        Button(L10n.text("Reload details")) {
                            refresh += 1
                            if expanded, let key { opened?.key = key }
                        }
                    }
                } else {
                    ProgressView().controlSize(.small)
                }
                if expanded, task.status == .waiting, !archived {
                    Button(L10n.text("Cancel run")) {
                        Task {
                            guard request.key == key, opened?.key == key else { return }
                            await workspace.cancel(task.id)
                        }
                    }
                    .desktopLink()
                    .disabled(workspace.isWorking)
                }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .buttonStyle(.desktopFlat)
        .disabled(sending)
        .privacySensitive()
        .onChange(of:workspace.state.revision) {
            if map != nil { map = nil; opened = nil }
        }
        .onChange(of: key) { _, current in
            if opened?.expanded(for: current, at: .now) == false { opened = nil }
        }
        .onDisappear { map = nil }
        .onChange(of: homeReview?.target(in: workspace), initial: true) { _, item in
            guard let item, let receipt = item.receiptID, item.taskID == task.id, item.chatID == task.chatID, task.status == .waiting,
                  !archived, let key else { return }
            homeReview?.clear()
            guard opened?.receipt != receipt || !expanded else { return }
            loaded = nil
            opened = Opening(key: key, receipt: receipt)
        }
        .task(id: request) {
            map = nil
            loaded = nil
            guard let request else { return }
            do {
                let revision = workspace.state.revision
                var query = [URLQueryItem(name:request.expanded ? "review" : "pending",value:"1")]
                let display = request.expanded && !archived && task.status == .completed
                if display { query.append(URLQueryItem(name:"map",value:"1")) }
                var details: OperationDetails = try await workspace.authenticated().get(
                    ["tasks", task.id.uuidString, "operations"],
                    query:query)
                try Task.checkCancellation()
                guard request.key == key else { return }
                if task.status == .waiting, let sequence = request.key.sequence, details.sequence != sequence {
                    throw ServerError.response(status: 409, message: "")
                }
                if let turn, !details.belongsToAnswer(turn, event: event) {
                    throw ServerError.invalidResponse
                }
                if let plan = details.plan,
                   !plan.matches(task: task, origin: origin, workspace: workspace.currentWorkspaceID,
                                 event: event, page: details, reviewing: request.expanded) || !plan.validCommandStatuses(details) {
                    throw ServerError.invalidResponse
                }
                if display, revision == workspace.state.revision, details.originDevice == workspace.deviceID,
                   let card = details.mapCard {
                    map = ChatMapCard(card,task:task.id)
                }
                details.mapCard = nil
                if request.expanded {
                    guard let verified = opened?.accepting(details, for: request.key, at: .now) else {
                        opened = nil
                        return
                    }
                    opened = verified
                }
                loaded = Load(key: request.key, details: details, expanded: request.expanded)
                if let duration = map?.ttl {
                    try await Task.sleep(for:.seconds(duration))
                    if request.key == key { map = nil }
                }
            } catch is CancellationError {
            } catch {
                guard !Task.isCancelled else { return }
                let failure: String
                if case ServerError.response(409, _) = error {
                    failure = L10n.text("This approval is no longer pending. Check Activity for the latest result.")
                } else {
                    failure = L10n.error(error.localizedDescription)
                }
                loaded = Load(key: request.key, failure: failure, expanded: request.expanded)
            }
        }
    }

    @ViewBuilder private func entries(_ details: OperationDetails) -> some View {
        let pause = details.pauseRuleConfirmation { respond(details, approve: true) }
        if details.unconfirmedComponentResult {
            Label(L10n.text("The component result is unknown. Verify it with the service before starting another request."),
                  systemImage: "questionmark.circle").foregroundStyle(DesktopWarning())
            if let row = details.componentReview, !row.text("operationID").isEmpty {
                DisclosureGroup(ccText("Receipt ID", "回执编号")) {
                    Text(verbatim: row.text("operationID")).desktopCodeFont().textSelection(.enabled)
                }
            }
        } else if let pause {
            Text(verbatim: pause.title).desktopUIFont(.headline)
            Text(verbatim: pause.summary).textSelection(.enabled)
        } else if let row = details.componentReview,
           let review = OperationReview(summary: row.text("summary"), detail: row["review"]) {
            VStack(alignment: .leading, spacing: 6) {
                Text(verbatim: review.operation).desktopUIFont(.headline)
                ReviewField(title: L10n.text("Effects"), value: review.effects.map(OperationReview.label).joined(separator: "\n"))
                ReviewField(title: L10n.text("Destination"), value: review.destination)
                if !review.account.isEmpty {
                    ReviewField(title: L10n.text("Account"), value: review.account)
                }
                if !review.resources.isEmpty {
                    ReviewField(title: L10n.text("Resources"), value: review.resources.joined(separator: "\n"))
                }
                Divider()
                Text(L10n.text("Content")).fontWeight(.medium)
                if review.arguments == "{}" {
                    Text(L10n.text("No additional parameters"))
                } else {
                    Text(verbatim: review.arguments).desktopCodeFont()
                }
            }
            .textSelection(.enabled).foregroundStyle(.primary)
        } else if !details.entries.isEmpty, let chat = workspace.state.chats.first(where: { $0.id == task.chatID }),
           let project = workspace.project(for: chat) {
            ReviewField(title: ccText("Project folder", "项目文件夹"), value: project.name)
        }
        if let deadline = details.componentDeadline { ActivityExpiry(date: deadline) }
        if details.entries.isEmpty && details.componentReview == nil && details.decisionStatus == nil && details.plan == nil {
            Text(L10n.text("No operation recorded yet."))
        }
        ForEach(details.entries, id: \.id) { entry in
            VStack(alignment: .leading, spacing: 4) {
                Text(L10n.text(entry.action.label)).fontWeight(.medium).foregroundStyle(.primary)
                ReviewField(title: ccText("Target", "目标"), value: entry.target)
                ReviewField(title: ccText("Device", "设备"), value: entry.deviceName)
                Text(L10n.text(entry.reasonLabel))
                if let expires = entry.expires, entry.status == .pending || entry.status == .approved {
                    ActivityExpiry(date: expires)
                }
                if entry.reason != "requiresMacIsolation" {
                    Text(L10n.text(entry.environment.label))
                    if entry.environment == .linuxVM {
                        LinuxPreparationNote()
                    } else if entry.action == .validate {
                        Text(L10n.text("An isolated copy runs with /bin/sh -eu. Shell built-ins only. No network access."))
                    }
                    Text(L10n.text("No network destination"))
                }
                if let code = entry.exitCode,
                   archived || details.plan?.steps.first(where: { $0.id == entry.id })?.exitCode == nil {
                    ReviewField(title: ccText("Exit code", "退出码"), value: String(code))
                }
                if let changes = entry.changes {
                    Divider()
                    Text(L10n.text("Proposed contents")).fontWeight(.medium)
                    Text(verbatim: changes).desktopCodeFont().foregroundStyle(.primary)
                    Divider()
                }
                DisclosureGroup(ccText("Verification details", "校验详情")) {
                    ReviewField(title: ccText("Payload", "数据量"), value: "\(entry.payloadBytes) B")
                    ReviewField(title: ccText("Script SHA-256", "脚本 SHA-256"), value: entry.scriptDigest)
                }
            }
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(10)
            .background(.quaternary.opacity(0.4), in: .rect(cornerRadius: 10))
        }
        if task.status == .waiting && !archived && (details.unconfirmedComponentResult || event?.unresolvedDelivery == true) {
            if !details.unconfirmedComponentResult {
                Text(L10n.text("The last request may already count toward usage. Continuing may use another request."))
                    .foregroundStyle(DesktopWarning())
            }
            if let session = ChatSession(workspace) {
                Button(L10n.text("Check recorded outcome")) {
                    Task {
                        guard let expected = key, opened?.key == expected, expected.session == session else { return }
                        await workspace.refreshHandoff(session: session)
                        guard expected == key, opened?.key == expected else { return }
                        refresh += 1
                        if let key { opened?.key = key }
                    }
                }
                .disabled(workspace.isWorking || workspace.isConnectionBusy)
                .accessibilityIdentifier("check-operation-outcome")
            }
        } else if task.status == .waiting && !archived {
            TimelineView(.periodic(from: .now, by: 1)) { tick in
                controls(details, at: tick.date, pause: pause)
            }
            .disabled(workspace.isWorking || workspace.isConnectionBusy)
        } else if task.status == .failed && !details.entries.isEmpty,
                  details.plan.map({ PlanProgress($0).finalReplyLimited }) != true {
            Text(L10n.text("Review the project settings before sending a new request."))
        }
    }

    @ViewBuilder private func controls(_ details: OperationDetails, at date: Date, pause: ComponentConfirmation?) -> some View {
        let control = details.control(at: date)
        switch control {
        case .review:
            if let target = details.reviewedHomeEvent(workspace: workspace.currentWorkspaceID, task: task.id, at: date) {
                HomeEventLinkPicker(workspace: workspace, target: target)
                    .id(target.receipt)
            }
            SettingsActions {
                if let pause {
                    Button(pause.button) {
                        Task {
                            do { try await pause.perform() }
                            catch {
                                guard opened?.key == key, loaded?.key == key else { return }
                                loaded?.details = nil
                                loaded?.failure = L10n.error(error.localizedDescription)
                            }
                        }
                    }
                    .buttonStyle(.desktopFlatProminent)
                    .accessibilityIdentifier("review-pause-automation")
                } else {
                    Button(L10n.text("Approve once")) { respond(details, approve: true) }
                        .buttonStyle(.desktopFlatProminent)
                }
                Button(L10n.text("Deny")) { respond(details, approve: false) }
            }
        case .resume, .verify:
            Button(control == .verify ? L10n.text("Verify result and continue") : L10n.text("Continue reply")) {
                respond(details, approve: nil)
            }
        case .expired:
            Text(L10n.text("Approval expired. Cancel and send a new request."))
        case .stop:
            Text(L10n.text("Cancel and check the project before sending a new request."))
        }
    }

    private func respond(_ details: OperationDetails, approve: Bool?) {
        guard !sending, let expected = key, loaded?.key == expected, opened?.key == expected,
              !details.unconfirmedComponentResult, event?.unresolvedDelivery != true else { return }
        sending = true
        Task {
            defer { sending = false }
            guard key == expected, opened?.key == expected, loaded?.expanded == true else { return }
            await workspace.respondToOperation(task.id, details: details, approve: approve)
            guard key == expected, opened?.key == expected else { return }
            refresh += 1
            if let key { opened?.key = key }
        }
    }
}

extension OperationDetails {
    /// Display the host-issued configuration change in place of the generic
    /// tool review. The Pause button is the one decision, never a second edit.
    func pauseRuleConfirmation(perform: @escaping @MainActor () async -> Void) -> ComponentConfirmation? {
        guard let row = componentReview, let detail = row["review"],
              detail["management"] == .string("pauseRule"),
              let review = OperationReview(summary: row.text("summary"), detail: detail),
              review.operation == "Pause automation", review.effects == ["update"],
              review.arguments == "enabled = false", review.account.isEmpty,
              review.resources.count == 1, let name = review.resources.first, !name.isEmpty else { return nil }
        return .automation(name: name, detail: review.destination + "\n" + L10n.text("Pause"),
                           button: L10n.text("Pause"), perform: perform)
    }
}
