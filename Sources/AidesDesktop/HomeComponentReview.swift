import AidesCore
import SwiftUI

/// A Home item is a pointer, not permission to approve. Only the host's
/// inspection of this particular page operation can supply a decision proof.
@MainActor @Observable
final class HomeComponentApproval {
    struct Review {
        let epoch: UUID
        let page: ComponentJSON
        let devices: DecisionDevices
        let summary: String
        let detail: ComponentJSON
        let digest: String
        let source: String
        let title: ReceiptOperationTitle?
    }

    let workspace: Workspace
    let item: HomeAgentItem
    private let client: ComponentClient
    private let lease: WorkspaceRouteLease
    private var opened: Review?
    private var closed = false
    private var started = false
    private(set) var busy = true
    private(set) var result: String?

    init(workspace: Workspace, item: HomeAgentItem, client: ComponentClient) {
        self.workspace = workspace
        self.item = item
        self.client = client
        lease = WorkspaceRouteLease(workspace)
    }

    private var connected: Bool {
        !closed && workspace.state.devices.contains { $0.id == lease.device } && lease.workspace != nil &&
            WorkspaceRouteLease(workspace) == lease && ChatSession(workspace) != nil
    }

    private var current: Bool {
        guard connected, !workspace.home.isRechecking, let home = workspace.home.snapshot,
              home.settings.enabled, home.workspaceID == lease.workspace,
              item.isComponentReview(in: workspace.state, now: .now),
              item.areaID == client.area, item.projectID == client.project,
              !item.id.isEmpty, !item.version.isEmpty else { return false }
        let matches = home.items.filter { $0.id == item.id }
        guard matches.count == 1, let live = matches.first else { return false }
        // Unrelated reminder metadata (e.g. marking it read) can change.
        return live.version == item.version && live.receiptID == item.receiptID &&
            live.isComponentReview(in: workspace.state, now: .now) &&
            live.areaID == item.areaID && live.projectID == item.projectID &&
            live.pageID == item.pageID && live.expiresAt == item.expiresAt
    }

    private var binding: ComponentJSON? {
        guard let pageID = item.pageID, let workspaceID = lease.workspace,
              client.catalog?["workspaceID"] == .string(workspaceID.uuidString) else { return nil }
        let pages = client.bindings.filter { $0.fieldID == pageID.uuidString }
        guard pages.count == 1, let page = pages.first,
              page.flag("enabled"), ["view", "widget"].contains(page.text("kind")),
              page["version"]?.intValue != nil, let connector = page["connector"]?.stringValue,
              client.bindings.count(where: { $0.fieldID == connector }) == 1,
              page.items("projects").isEmpty || item.projectID.map({ page.strings("projects").contains($0.uuidString) }) == true,
              !client.pagePresentation(page).needsReview else { return nil }
        return page
    }

    var review: Review? {
        guard let opened, current, opened.epoch == client.epoch, binding == opened.page,
              workspace.state.devices.contains(where: { $0.id == opened.devices.origin }),
              opened.devices.executor.map({ id in workspace.state.devices.contains { $0.id == id } }) != false
        else { return nil }
        return opened
    }

    var projectName: String? {
        guard let project = item.projectID, current else { return nil }
        return workspace.state.projects.first { $0.id == project && $0.areaID == item.areaID }?.name
    }

    func inspect() async {
        guard !started else { return }
        started = true
        defer { busy = false }
        guard current, let key = item.receiptID else { return }
        await client.refresh(force: true)
        guard !Task.isCancelled, current, let page = binding else { return }
        let epoch = client.epoch
        let id = ComponentJSON.string(key.uuidString)
        guard let response = try? await client.pageRequest("approve", binding: page,
            fields: ["approval": id, "inspect": .bool(true)]),
              !Task.isCancelled, current, epoch == client.epoch, binding == page,
              response["status"] == .string("waiting"),
              response["approval"] == nil || response["approval"] == id,
              let detail = response["review"],
              let fields = OperationReview(summary: response.text("summary"), detail: detail)
        else { return }
        let digest = response.text("reviewDigest")
        let devices = DecisionDevices(response)
        guard digest.utf8.count == 64, digest.allSatisfy({ $0.isASCII && $0.isHexDigit }),
              devices.origin != nil,
              response["executionDevice"] == nil || response["executionDevice"] == .null || devices.executor != nil,
              devices.approver == nil, devices.cancelledBy == nil else { return }
        opened = Review(epoch: epoch, page: page, devices: devices, summary: response.text("summary"),
            detail: detail, digest: digest, source: client.botReviewSource(
                client.pagePresentation(page).label, binding: page, operation: fields.operation),
            title: ReceiptOperationTitle(fields.operation, page: page, client: client))
    }

    func close() {
        guard !closed else { return }
        closed = true
        opened = nil
        client.invalidate()
    }

    func decide(allow: Bool) async {
        guard !busy, !Task.isCancelled, let review, let receipt = item.receiptID else { return }
        // Retire this inspection before the first suspension, including on an
        // unknown delivery. Only a read of this receipt can settle that case.
        opened = nil
        busy = true
        defer { busy = false }
        let id = ComponentJSON.string(receipt.uuidString)
        let response = try? await client.pageRequest("approve", binding: review.page, fields: [
            "approval": id, "allow": .bool(allow), "reviewDigest": .string(review.digest)
        ])
        guard connected else { return }
        var status = response?.text("status")
        if response == nil, client.epoch == review.epoch {
            status = await client.confirmedStatus(of: id, for: review.page)
        }
        guard connected else { return }
        if let notice = response?.appleGatewayNotice { result = notice }
        else {
            result = switch status {
            case "ok": L10n.text("Completed")
            case "denied": L10n.text("Denied")
            case "failed": L10n.text("Failed")
            case "cancelled": L10n.text("Cancelled")
            default: L10n.text("Check the destination before taking further action. Aides will not send this again.")
            }
        }
        await workspace.home.refresh()
    }
}

struct HomeComponentReview: View {
    @Environment(\.dismiss) private var dismiss
    @ViewState private var approval: HomeComponentApproval

    init(workspace: Workspace, item: HomeAgentItem) {
        self.init(approval: HomeComponentApproval(workspace: workspace, item: item,
            client: ComponentClient(workspace: workspace, area: item.areaID, project: item.projectID)))
    }

    init(approval: HomeComponentApproval) {
        _approval = ViewState(initialValue: approval)
    }

    var body: some View {
        ZStack {
            if let review = approval.review {
                ComponentApprovalSheet(source: review.source, summary: review.summary, detail: review.detail,
                    devices: review.devices.labels(in: approval.workspace, reviewing: true),
                    expires: approval.item.expiresWithApproval == true ? approval.item.expiresAt : nil,
                    operationTitle: review.title, project: approval.projectName, cancelEffect: .leavePending) { choice in
                    guard let choice else { close(); return }
                    Task { await approval.decide(allow: choice) }
                }
            } else if let result = approval.result {
                WorkspaceInformationSheet(message: result)
            } else if approval.busy {
                VStack(spacing: 16) {
                    ProgressView().controlSize(.small)
                    Button(L10n.text("Close"), action: close).keyboardShortcut(.cancelAction)
                }
                .reviewSheetSize()
            } else {
                WorkspaceInformationSheet(message: L10n.text("Home has changed. Check the latest items and try again."))
            }
        }
        .privacySensitive()
        .task { await approval.inspect() }
        .task {
            guard let end = approval.item.expiresAt else { return }
            do { try await Task.sleep(for: .seconds(max(0, end.timeIntervalSinceNow))) } catch { return }
            if approval.result == nil { close() }
        }
        .onDisappear { approval.close() }
    }

    private func close() {
        approval.close()
        dismiss()
    }
}
