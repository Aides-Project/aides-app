import AidesCore
import SwiftUI

/// A page may close before its pending action is decided. Keep only its
/// identity for the lifetime of this connection, never the submitted fields,
/// the review text, or permission to apply an earlier inspection.
@MainActor @Observable final class PageReviewBookmarks {
    struct Page: Hashable {
        let id: UUID
        let version: Int

        init?(_ row: ComponentJSON) {
            guard let id = UUID(uuidString: row.fieldID), let version = row["version"]?.intValue, version > 0 else { return nil }
            self.id = id
            self.version = version
        }
    }

    struct Scope: Hashable {
        let lease: WorkspaceRouteLease
        let area: UUID
        let project: UUID?
        let page: Page
        let planner: Bool
    }

    struct Ticket: Equatable {
        let scope: Scope
        let target: Page
        let id: UUID
        let end: ContinuousClock.Instant
        var approval: ComponentJSON { .string(id.uuidString) }
    }

    struct Review {
        let ticket: Ticket
        let epoch: UUID
        let page: ComponentJSON
        let response: ComponentJSON
    }

    private let now: () -> ContinuousClock.Instant
    init(now: @escaping () -> ContinuousClock.Instant = { .now }) { self.now = now }

    // Distinct windows can submit before either receives its receipt. Never
    // replace a live receipt when another response arrives for the same page.
    private var pointers: [Ticket] = []
    private var deciding: Set<UUID> = []

    func isDeciding(_ ticket: Ticket) -> Bool { deciding.contains(ticket.id) }

    /// Claim immediately before dispatch, including after a hop through a
    /// page's own launch queue. Keep the page disabled until reconciliation.
    func claim(_ review: Review, in workspace: Workspace, client: ComponentClient) -> Bool {
        guard !Task.isCancelled, isCurrent(review, in: workspace, client: client) else { return false }
        return deciding.insert(review.ticket.id).inserted
    }

    /// A waiting response must identify this manual invocation. An automatic
    /// read, a different action or a different ID can never enter the sheet.
    static func matches(_ response: ComponentJSON, requestID: ComponentJSON?, operation: String, readOnly: Bool) -> Bool {
        guard !readOnly, response.text("status") == "waiting", let requestID,
              UUID(uuidString: requestID.stringValue ?? "") != nil, response["approval"] == requestID,
              let detail = OperationReview(summary: response.text("summary"), detail: response["review"]) else { return false }
        return detail.operation.utf8.elementsEqual(operation.utf8)
    }

    func claim(_ id: UUID, source: ComponentJSON, planner: Bool, in workspace: Workspace, client: ComponentClient) -> Bool {
        guard !Task.isCancelled, let key = scope(source, planner: planner, in: workspace, client: client),
              let ticket = pointers.first(where: { $0.scope == key && $0.id == id }),
              page(for: ticket, in: workspace, client: client) != nil else { return false }
        return deciding.insert(id).inserted
    }

    private func scope(_ source: ComponentJSON, planner: Bool, in workspace: Workspace,
                       client: ComponentClient) -> Scope? {
        let lease = WorkspaceRouteLease(workspace)
        guard ChatSession(workspace) != nil, let origin = lease.device, let id = lease.workspace,
              workspace.state.devices.contains(where: { $0.id == origin }),
              client.catalog?["workspaceID"] == .string(id.uuidString), let area = client.area,
              workspace.state.areas.contains(where: { $0.id == area }),
              let page = Page(source), source["area"] == .string(area.uuidString),
              source.flag("enabled"), source.text("kind") == "view" ||
                  (!planner && source.text("kind") == "widget" && (try? client.visibleWidget(matching: source)) != nil),
              client.bindings.filter({ $0.fieldID == source.fieldID }) == [source],
              !client.pagePresentation(source).needsReview else { return nil }
        let project = client.pageProject(source)
        if let project, !workspace.state.projects.contains(where: { $0.id == project && $0.areaID == area }) { return nil }
        return Scope(lease: lease, area: area, project: project, page: page, planner: planner)
    }

    func hold(_ response: ComponentJSON, source: ComponentJSON, target: ComponentJSON,
              planner: Bool, in workspace: Workspace, client: ComponentClient) {
        guard response.text("status") == "waiting", let id = UUID(uuidString: response.text("approval")),
              let key = scope(source, planner: planner, in: workspace, client: client),
              let page = Page(target), planner || source == target,
              client.pageProject(target) == key.project else { return }
        let ticket = Ticket(scope: key, target: page, id: id, end: now() + .seconds(300))
        guard !pointers.contains(where: { $0.id == id }) else { return }
        pointers.append(ticket)
        Task { [weak self] in
            do { try await Task.sleep(until: ticket.end, clock: .continuous) } catch { return }
            if self?.isDeciding(ticket) == false { self?.clear(id) }
        }
    }

    func clear(_ id: UUID) {
        deciding.remove(id)
        pointers.removeAll { $0.id == id }
    }

    func ticket(for source: ComponentJSON, planner: Bool, in workspace: Workspace,
                client: ComponentClient) -> Ticket? {
        guard !pointers.isEmpty, let key = scope(source, planner: planner, in: workspace, client: client) else { return nil }
        return pointers.first { $0.scope == key && page(for: $0, in: workspace, client: client) != nil }
    }

    fileprivate func page(for ticket: Ticket, in workspace: Workspace, client: ComponentClient) -> ComponentJSON? {
        let key = ticket.scope
        guard pointers.contains(ticket), ticket.end > now() || isDeciding(ticket),
              let source = client.bindings.first(where: { Page($0) == key.page }),
              scope(source, planner: key.planner, in: workspace, client: client) == key else { return nil }
        let matches = client.bindings.filter { $0.fieldID == ticket.target.id.uuidString }
        guard matches.count == 1, let page = matches.first, Page(page) == ticket.target,
              page.flag("enabled"), page["area"] == source["area"],
              page.text("kind") == "view" || (!key.planner && source == page), client.pageProject(page) == key.project,
              page.items("projects").isEmpty || key.project.map({ page.strings("projects").contains($0.uuidString) }) == true,
              !client.pagePresentation(page).needsReview else { return nil }
        return page
    }

    func isCurrent(_ review: Review, in workspace: Workspace, client: ComponentClient) -> Bool {
        let devices = DecisionDevices(review.response)
        return !isDeciding(review.ticket) && client.epoch == review.epoch && page(for: review.ticket, in: workspace, client: client) == review.page &&
            devices.origin == review.ticket.scope.lease.device &&
            workspace.state.devices.contains { $0.id == devices.origin } &&
            devices.executor.map { id in workspace.state.devices.contains { $0.id == id } } != false
    }

    func inspect(_ ticket: Ticket, in workspace: Workspace, client: ComponentClient) async throws -> Review {
        guard !isDeciding(ticket), let page = page(for: ticket, in: workspace, client: client) else { throw CancellationError() }
        let epoch = client.epoch
        let value = try await client.pageRequest("approve", binding: page,
            fields: ["approval":ticket.approval, "inspect":.bool(true)])
        try Task.checkCancellation()
        let digest = value.text("reviewDigest")
        let devices = DecisionDevices(value)
        let result = Review(ticket: ticket, epoch: epoch, page: page,
                            response: value.updating("approval", ticket.approval))
        guard value["approval"] == nil || value["approval"] == ticket.approval,
              value["status"] == .string("waiting"), let detail = value["review"],
              OperationReview(summary: value.text("summary"), detail: detail) != nil,
              digest.utf8.count == 64, digest.allSatisfy(\.isHexDigit),
              value["executionDevice"] == nil || value["executionDevice"] == .null || devices.executor != nil,
              devices.approver == nil, devices.cancelledBy == nil,
              isCurrent(result, in: workspace, client: client) else { throw ServerError.invalidResponse }
        return result
    }

    /// A re-created page has no original draft or selection. Its receipt can
    /// be decided, but its output must not be applied to an unrelated form.
    func decide(_ review: Review, allow: Bool, in workspace: Workspace, client: ComponentClient) async -> String? {
        guard let digest = review.response["reviewDigest"],
              claim(review, in: workspace, client: client) else { return nil }
        defer { clear(review.ticket.id) }
        let approval = review.ticket.approval
        let reply = try? await client.pageRequest("approve", binding: review.page,
            fields: ["approval":approval, "allow":.bool(allow), "reviewDigest":digest])
        guard page(for: review.ticket, in: workspace, client: client) == review.page,
              client.epoch == review.epoch else { return nil }
        if let reply { return reply.text("status") }
        let status = await client.confirmedStatus(of: approval, for: review.page)
        guard page(for: review.ticket, in: workspace, client: client) == review.page,
              client.epoch == review.epoch else { return nil }
        return status
    }
}

/// Reopening is a read of the original, still-authorized operation. A page
/// which still owns its form can use its normal decision/result handling.
struct PageReviewLink: View {
    let workspace: Workspace
    let client: ComponentClient
    let ticket: PageReviewBookmarks.Ticket
    let resume: (PageReviewBookmarks.Review, Bool) -> Bool
    let report: (String) -> Void
    @ViewState private var opened: PageReviewBookmarks.Review?
    @ViewState private var loading = false
    @ViewState private var unavailable = false

    var body: some View {
        HStack {
            Button(L10n.text("Open approval")) {
                guard !loading else { return }
                loading = true
                Task { await inspect() }
            }
            .accessibilityIdentifier("open-page-approval")
            .disabled(loading || workspace.pageReviews.isDeciding(ticket))
            if loading { ProgressView().controlSize(.small) }
            if unavailable { Text(L10n.text("Unavailable")).foregroundStyle(DesktopSecondary()) }
        }
        .sheet(isPresented: Binding(get: {
            opened.map { workspace.pageReviews.isCurrent($0, in: workspace, client: client) } == true
        }, set: { if !$0 { opened = nil } })) {
            if let review = opened, workspace.pageReviews.isCurrent(review, in: workspace, client: client) {
                let value = review.response
                ComponentApprovalSheet(source: client.pagePresentation(review.page).label,
                    summary: value.text("summary"), detail: value["review"],
                    devices: DecisionDevices(value).labels(in: workspace, reviewing: true),
                    cancelEffect: .leavePending) { choice in
                    guard opened != nil else { return }
                    opened = nil
                    guard let choice, workspace.pageReviews.isCurrent(review, in: workspace, client: client),
                          !resume(review, choice) else { return }
                    Task {
                        let status = await workspace.pageReviews.decide(review, allow: choice, in: workspace, client: client)
                        if WorkspaceRouteLease(workspace) == ticket.scope.lease, review.epoch == client.epoch {
                            report(outcome(status))
                        }
                    }
                }
            }
        }
        .onDisappear { opened = nil }
    }

    private func inspect() async {
        defer { loading = false }
        unavailable = false
        do {
            opened = try await workspace.pageReviews.inspect(ticket, in: workspace, client: client)
        } catch ServerError.response(let code, _) where [403, 404, 409, 410].contains(code) {
            guard !workspace.pageReviews.isDeciding(ticket),
                  let page = workspace.pageReviews.page(for: ticket, in: workspace, client: client) else { return }
            let epoch = client.epoch
            let status = await client.confirmedStatus(of: ticket.approval, for: page)
            guard !workspace.pageReviews.isDeciding(ticket), client.epoch == epoch,
                  workspace.pageReviews.page(for: ticket, in: workspace, client: client) == page else { return }
            workspace.pageReviews.clear(ticket.id)
            if WorkspaceRouteLease(workspace) == ticket.scope.lease { report(outcome(status)) }
        } catch {
            unavailable = true
        }
    }

    private func outcome(_ status: String?) -> String {
        switch status {
        case "ok": L10n.text("Completed")
        case "denied": L10n.text("Denied")
        case "failed": L10n.text("Failed")
        case "cancelled": L10n.text("Cancelled")
        default: L10n.text("Check the destination before taking further action. Aides will not send this again.")
        }
    }
}
