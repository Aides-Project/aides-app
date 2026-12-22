import AidesCore
import SwiftUI

struct ProjectOperationRow: View {
    let workspace: Workspace
    let task: RunSummary
    let event: TaskProgress?
    let archived: Bool
    @ViewState private var expanded = false
    @ViewState private var loaded: Load?
    @ViewState private var refresh = 0

    private struct Key: Equatable {
        let run: UUID
        let device: UUID?
        let status: WorkStatus
        let updated: Date
        let sequence: Int?
        let binding: UUID?
        let approval: UUID?
        let refresh: Int
    }

    private struct Load {
        let key: Key
        var details: OperationDetails?
        var failure: String?
    }

    private var key: Key? {
        guard expanded || task.status == .waiting, workspace.isConnected,
              let chat = workspace.state.chats.first(where: { $0.id == task.chatID }) else { return nil }
        return Key(run: task.id, device: workspace.deviceID, status: task.status,
                   updated: task.updatedAt, sequence: event?.sequence,
                   binding: workspace.project(for: chat)?.checkBinding?.id,
                   approval: chat.approval?.version, refresh: refresh)
    }

    var body: some View {
        let request = key
        VStack(alignment: .leading, spacing: 8) {
            if task.status != .waiting {
                Button {
                    expanded.toggle()
                } label: {
                    Label(L10n.text("Project check details"), systemImage: expanded ? "chevron.down" : "chevron.right")
                }
                .buttonStyle(.plain)
            }
            if let request {
                if let loaded, loaded.key == request {
                    if let details = loaded.details {
                        entries(details)
                    } else if let failure = loaded.failure {
                        Text(failure)
                        Button(L10n.text("Reload details")) { refresh += 1 }
                    }
                } else {
                    ProgressView().controlSize(.small)
                }
                if task.status == .waiting, !archived {
                    Button(loaded?.details?.componentReview != nil ? L10n.text("Cancel") : L10n.text("Cancel project check")) {
                        Task { await workspace.cancel(task.id) }
                    }
                    .desktopLink()
                    .disabled(workspace.isWorking)
                }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .task(id: request) {
            loaded = nil
            guard let request else { return }
            do {
                let details: OperationDetails = try await workspace.authenticated().get(["tasks", task.id.uuidString, "operations"])
                try Task.checkCancellation()
                loaded = Load(key: request, details: details)
            } catch is CancellationError {
            } catch {
                if !Task.isCancelled { loaded = Load(key: request, failure: L10n.error(error.localizedDescription)) }
            }
        }
    }

    @ViewBuilder private func entries(_ details: OperationDetails) -> some View {
        if let row = details.componentReview, row.text("status") == "unknown" {
            Text(L10n.text("The component result is unknown. Verify it with the service before starting another request."))
            Text(verbatim: row.text("operationID")).desktopCodeFont().textSelection(.enabled)
        } else if let row = details.componentReview,
           let review = OperationReview(summary: row.text("summary"), detail: row["review"]) {
            VStack(alignment: .leading, spacing: 6) {
                Text(L10n.text("Aides · Review operation")).desktopUIFont(.headline)
                Text(verbatim: review.operation).fontWeight(.medium)
                Text(verbatim: review.effects.map(OperationReview.label).joined(separator: " · "))
                Text(L10n.text("Destination")).fontWeight(.medium)
                Text(verbatim: review.destination)
                if !review.account.isEmpty {
                    Text(L10n.text("Account")).fontWeight(.medium)
                    Text(verbatim: review.account)
                }
                if !review.resources.isEmpty {
                    Text(L10n.text("Resources")).fontWeight(.medium)
                    Text(verbatim: review.resources.joined(separator: "\n"))
                }
                Text(L10n.text("Content")).fontWeight(.medium)
                Text(verbatim: review.arguments).desktopCodeFont()
            }
            .textSelection(.enabled).foregroundStyle(.primary)
        } else if let chat = workspace.state.chats.first(where: { $0.id == task.chatID }),
           let project = workspace.project(for: chat) {
            Text(L10n.text("Project folder · \(project.name)"))
        }
        if details.entries.isEmpty && details.componentReview == nil {
            Text(L10n.text("No operation recorded yet."))
        }
        ForEach(details.entries, id: \.id) { entry in
            VStack(alignment: .leading, spacing: 4) {
                Text(L10n.text(entry.action.label)).fontWeight(.medium).foregroundStyle(.primary)
                Text(L10n.text("Target · \(entry.target)"))
                Text(L10n.text("Device · \(entry.deviceName)"))
                if entry.reason != "requiresMacIsolation" {
                    Text(L10n.text(entry.environment.label))
                    if entry.environment == .linuxVM {
                        LinuxPreparationNote()
                    } else if entry.action == .validate {
                        Text(L10n.text("An isolated copy runs with /bin/sh -eu. Shell built-ins only. No network access."))
                    }
                    Text(L10n.text("No network destination"))
                }
                Text(L10n.text("Payload · \(entry.payloadBytes) bytes"))
                Text(L10n.text("Script SHA-256 · \(entry.scriptDigest)")).desktopUIFont(.caption, design: .monospaced)
                if let code = entry.exitCode { Text(L10n.text("Exit code · \(code)")) }
                if let changes = entry.changes {
                    Text(L10n.text("Proposed contents")).fontWeight(.medium)
                    Text(verbatim: changes).desktopCodeFont().foregroundStyle(.primary)
                }
                Text(L10n.text(entry.reasonLabel))
                if let expires = entry.expires {
                    Text(L10n.text("Expires at \(expires.formatted(.dateTime.hour().minute().second().locale(L10n.locale)))"))
                }
            }
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(10)
            .background(.quaternary.opacity(0.4), in: .rect(cornerRadius: 10))
        }
        if task.status == .waiting && !archived && details.componentReview?.text("status") != "unknown" {
            TimelineView(.periodic(from: .now, by: 1)) { tick in
                controls(details, at: tick.date)
            }
            .disabled(workspace.isWorking || workspace.isConnectionBusy)
        } else if task.status == .failed {
            Text(L10n.text("Review the project settings before sending a new request."))
        }
    }

    @ViewBuilder private func controls(_ details: OperationDetails, at date: Date) -> some View {
        let control = details.control(at: date)
        switch control {
        case .review:
            HStack {
                Button(L10n.text("Approve once")) { respond(details, approve: true) }
                    .buttonStyle(.desktopFlatProminent)
                Button(L10n.text("Deny")) { respond(details, approve: false) }
            }
        case .resume, .verify:
            if event?.reason == .deliveryUnknown {
                Text(L10n.text("The last request may already count toward usage. Continuing may use another request."))
            }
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
        guard loaded?.key == key else { return }
        Task {
            await workspace.respondToOperation(task.id, details: details, approve: approve)
            refresh += 1
        }
    }
}
