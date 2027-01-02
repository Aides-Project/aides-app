#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct PageReviewBookmarkTests {
    private func fixture(project: UUID? = UUID(), widget: Bool = false) async throws -> PageApprovalFixture {
        let host = PageApprovalFixture(project: project)
        host.origin = host.reviewer.id
        host.widget = widget
        host.translation = widget
        _ = try host.open()
        host.publish([])
        await host.client.refresh()
        return host
    }

    private func hold(_ host: PageApprovalFixture, in bookmarks: PageReviewBookmarks) {
        let request = host.inspection.updating("approval", .string(host.key.uuidString))
        bookmarks.hold(request, source: host.binding, target: host.binding, planner: false,
                       in: host.workspace, client: host.client)
    }

    @Test(arguments: [false, true])
    func widgetButtonSharesOneReviewAcrossVisibleSizes(_ remove: Bool) async throws {
        let host = try await fixture(project: nil, widget: true)
        let client = host.client, workspace = host.workspace
        let marks = workspace.pageReviews
        let cards = try #require(client.widgetLayout.grid?.visible)
        #expect(cards.count == 2 && Set(cards.map(\.size)) == [.small, .large])
        let small = try #require(cards.first { $0.size == .small })
        let large = try #require(cards.first { $0.size == .large })
        #expect(small.id != large.id && small.bindingID == large.bindingID)
        let source = try #require(client.bindings.first { $0.fieldID == small.bindingID })
        let other = try #require(client.bindings.first { $0.fieldID == large.bindingID })
        let dashboard = DashboardGridCards(client)
        try #require(dashboard.content(small.id) == .live(source) && dashboard.content(large.id) == .live(other))
        #expect(host.actions == ["catalog"])
        // Only an explicit outbound button press starts this operation.
        let id = ComponentJSON.string(host.key.uuidString)
        let pending = try await client.pageRequest("invoke", binding: source, fields: [
            "operation": .string(host.operation), "source": .string("translate-button"),
            "input": .object([:]), "requestID": id, "readOnly": .bool(false)
        ])
        try #require(pending["review"]?.strings("effects").contains("outbound") == true)
        try #require(PageReviewBookmarks.matches(pending, requestID: id, operation: host.operation, readOnly: false))
        #expect(!PageReviewBookmarks.matches(pending, requestID: id, operation: host.operation, readOnly: true))
        #expect(!PageReviewBookmarks.matches(pending, requestID: id, operation: "create", readOnly: false))
        #expect(!PageReviewBookmarks.matches(pending, requestID: .string(UUID().uuidString), operation: host.operation, readOnly: false))
        marks.hold(pending, source: source, target: source, planner: false, in: workspace, client: client)
        let ticket = try #require(marks.ticket(for: source, planner: false, in: workspace, client: client))
        let sibling = try #require(marks.ticket(for: other, planner: false, in: workspace, client: client))
        #expect(sibling == ticket)
        let first = try await marks.inspect(ticket, in: workspace, client: client)
        let second = try await marks.inspect(sibling, in: workspace, client: client)
        #expect(host.actions == ["catalog", "invoke", "approve", "approve"] && host.decisions.isEmpty)
        if remove {
            host.widgetHidden = true
            await client.refresh(force: true)
            #expect(!client.widgetLayout.isVisible(bindingID: small.bindingID))
            #expect(marks.ticket(for: host.binding, planner: false, in: workspace, client: client) == nil)
            marks.hold(pending, source: host.binding, target: host.binding, planner: false, in: workspace, client: client)
            #expect(marks.ticket(for: host.binding, planner: false, in: workspace, client: client) == nil)
            #expect(await marks.decide(first, allow: false, in: workspace, client: client) == nil)
        } else {
            #expect(await marks.decide(first, allow: false, in: workspace, client: client) == "denied")
            #expect(host.decisions.count == 1 && host.decisions.first?["allow"] == .bool(false))
        }
        #expect(await marks.decide(second, allow: true, in: workspace, client: client) == nil)
        let stale = try? await marks.inspect(sibling, in: workspace, client: client)
        #expect(stale == nil && host.actions.count == 5)
        #expect(host.decisions.count == (remove ? 0 : 1))
        #expect(host.status == (remove ? "waiting" : "denied"))
    }

    @Test func distinctInitialReceiptsOnOnePageRemainIndependentlyBound() async throws {
        let host = try await fixture()
        let marks = host.workspace.pageReviews
        let another = UUID()
        let id = ComponentJSON.string(host.key.uuidString)
        let reply = host.inspection.updating("approval", id)
        #expect(PageReviewBookmarks.matches(reply, requestID: id, operation: host.operation, readOnly: false))
        #expect(!PageReviewBookmarks.matches(reply, requestID: id, operation: host.operation, readOnly: true))
        #expect(!PageReviewBookmarks.matches(reply, requestID: id, operation: "another", readOnly: false))
        #expect(!PageReviewBookmarks.matches(reply, requestID: .string(another.uuidString), operation: host.operation, readOnly: false))
        hold(host, in: marks)
        marks.hold(reply.updating("approval", .string(another.uuidString)), source: host.binding,
                   target: host.binding, planner: false, in: host.workspace, client: host.client)
        let first = try #require(marks.ticket(for: host.binding, planner: false, in: host.workspace, client: host.client))
        #expect(first.id == host.key)
        let review = try await marks.inspect(first, in: host.workspace, client: host.client)
        #expect(marks.claim(first.id, source: host.binding, planner: false, in: host.workspace, client: host.client))
        #expect(!marks.claim(review, in: host.workspace, client: host.client))
        marks.clear(first.id)
        #expect(marks.ticket(for: host.binding, planner: false, in: host.workspace, client: host.client)?.id == another)
        #expect(!marks.claim(first.id, source: host.binding, planner: false, in: host.workspace, client: host.client))
        #expect(host.decisions.isEmpty)
    }

    @Test func claimedTicketStaysVisibleButCannotSendUntilCleared() async throws {
        let host = try await fixture()
        let workspace = host.workspace
        var now = ContinuousClock.now
        let marks = PageReviewBookmarks(now: { now })
        hold(host, in: marks)
        let other = host.makeClient()
        await other.refresh()
        let ticket = try #require(marks.ticket(for: host.binding, planner: false, in: workspace, client: host.client))
        let first = try await marks.inspect(ticket, in: workspace, client: host.client)
        let second = try await marks.inspect(ticket, in: workspace, client: other)
        try #require(marks.claim(first, in: workspace, client: host.client))
        for delay in [0, 301] {
            now += .seconds(delay)
            #expect(marks.isDeciding(ticket))
            #expect(marks.ticket(for: host.binding, planner: false, in: workspace, client: other) == ticket)
            #expect(!marks.claim(second, in: workspace, client: other))
            #expect(!marks.claim(ticket.id, source: host.binding, planner: false, in: workspace, client: other))
            let blocked = try? await marks.inspect(ticket, in: workspace, client: other)
            #expect(blocked == nil)
            #expect(await marks.decide(second, allow: false, in: workspace, client: other) == nil)
            #expect(await marks.decide(first, allow: true, in: workspace, client: host.client) == nil)
        }
        marks.clear(ticket.id)
        #expect(!marks.isDeciding(ticket))
        #expect(marks.ticket(for: host.binding, planner: false, in: workspace, client: host.client) == nil)
        #expect(!marks.claim(first, in: workspace, client: host.client))
        #expect(host.actions == ["catalog", "catalog", "approve", "approve"] && host.decisions.isEmpty)
    }

    @Test(arguments: [false, true])
    func closingTwiceAndReturningWithANewClientNeedsANewInspection(_ allow: Bool) async throws {
        let host = try await fixture(project: allow ? UUID() : nil)
        let workspace = host.workspace
        let marks = workspace.pageReviews
        hold(host, in: marks)
        let ticket = try #require(marks.ticket(for: host.binding, planner: false, in: workspace, client: host.client))
        #expect(workspace.home.snapshot?.items == [] && ticket.id == host.key)
        #expect(host.actions == ["catalog"])
        for _ in 0..<2 {
            let review = try await marks.inspect(ticket, in: workspace, client: host.client)
            #expect(marks.isCurrent(review, in: workspace, client: host.client))
            #expect(review.response["approval"] == ticket.approval)
            // Dismissing the sheet drops the transient review without deciding.
            #expect(marks.ticket(for: host.binding, planner: false, in: workspace, client: host.client) == ticket)
        }
        #expect(host.status == "waiting" && host.decisions.isEmpty)
        host.client.invalidate()
        let next = host.makeClient()
        await next.refresh()
        host.proof = String(repeating: "c", count: 64)
        let returned = try #require(marks.ticket(for: host.binding, planner: false, in: workspace, client: next))
        #expect(returned == ticket)
        let review = try await marks.inspect(returned, in: workspace, client: next)
        #expect(host.actions == ["catalog", "approve", "approve", "catalog", "approve"])
        #expect(host.requests.filter { $0["inspect"] == .bool(true) }.count == 3 && host.decisions.isEmpty)
        let status = await marks.decide(review, allow: allow, in: workspace, client: next)
        #expect(status == (allow ? "ok" : "denied"))
        #expect(await marks.decide(review, allow: !allow, in: workspace, client: next) == nil)
        #expect(host.decisions.count == 1 && host.decisions.first?["reviewDigest"] == .string(host.proof))
        #expect(marks.ticket(for: host.binding, planner: false, in: workspace, client: next) == nil)
    }

    @Test(arguments: [false, true])
    func lostReplyReconcilesOnlyTheOriginalReceipt(_ unknown: Bool) async throws {
        let host = try await fixture()
        let marks = host.workspace.pageReviews
        hold(host, in: marks)
        let ticket = try #require(marks.ticket(for: host.binding, planner: false, in: host.workspace, client: host.client))
        let review = try await marks.inspect(ticket, in: host.workspace, client: host.client)
        host.loseResponse = true
        host.unknown = unknown
        let result = await marks.decide(review, allow: true, in: host.workspace, client: host.client)
        #expect(result == (unknown ? nil : "ok"))
        #expect(await marks.decide(review, allow: true, in: host.workspace, client: host.client) == nil)
        #expect(host.actions == ["catalog", "approve", "approve", "pageStatus"])
        #expect(host.status == "ok" && host.decisions.count == 1)
        #expect(marks.ticket(for: host.binding, planner: false, in: host.workspace, client: host.client) == nil)
    }

    @Test(arguments: ["device", "unpaired", "executor", "disconnected", "binding", "version", "project", "areaRemoved", "projectRemoved", "cleared"])
    func invalidatedReviewCannotDecide(_ change: String) async throws {
        let host = try await fixture()
        let marks = host.workspace.pageReviews
        hold(host, in: marks)
        let ticket = try #require(marks.ticket(for: host.binding, planner: false, in: host.workspace, client: host.client))
        let review = try await marks.inspect(ticket, in: host.workspace, client: host.client)
        switch change {
        case "device": host.workspace.deviceID = host.laptop.id
        case "unpaired": host.workspace.state.devices.removeAll { $0.id == host.reviewer.id }
        case "executor": host.workspace.state.devices.removeAll { $0.id == host.desktop.id }
        case "disconnected": host.workspace.isConnected = false
        case "binding": host.hidden = true; await host.client.refresh(force: true)
        case "version": host.version += 1; await host.client.refresh(force: true)
        case "areaRemoved": host.workspace.state.areas = []
        case "projectRemoved": host.workspace.state.projects = []
        case "project": host.otherProject = true; await host.client.refresh(force: true)
        default: marks.clear(host.key)
        }
        #expect(!marks.isCurrent(review, in: host.workspace, client: host.client))
        #expect(await marks.decide(review, allow: true, in: host.workspace, client: host.client) == nil)
        #expect(await marks.decide(review, allow: false, in: host.workspace, client: host.client) == nil)
        #expect(host.status == "waiting" && host.decisions.isEmpty)
    }

    @Test(arguments: ["withdrawn", "otherOrigin", "receipt", "detail"])
    func lateOrUnrelatedInspectionCannotOpen(_ change: String) async throws {
        let host = try await fixture()
        let marks = host.workspace.pageReviews
        hold(host, in: marks)
        let ticket = try #require(marks.ticket(for: host.binding, planner: false, in: host.workspace, client: host.client))
        host.duringInspection = { [unowned host] in
            switch change {
            case "withdrawn": marks.clear(host.key)
            case "otherOrigin": host.origin = host.laptop.id
            case "receipt": host.corrupt = "approval"
            default: host.corrupt = "review"
            }
        }
        let review = try? await marks.inspect(ticket, in: host.workspace, client: host.client)
        #expect(review == nil && host.actions == ["catalog", "approve"] && host.decisions.isEmpty)
    }

    @Test func plannerAndOrdinaryPageDoNotShareABookmark() async throws {
        let host = try await fixture()
        let marks = host.workspace.pageReviews
        let source = host.binding.updating("id", .string(UUID().uuidString))
        let client = ComponentClient(area: host.area, project: host.project) { fields in
            if fields["action"] == .string("catalog") {
                return host.catalog.updating("bindings", .array(host.catalog.items("bindings") + [source]))
            }
            let action = try #require(fields["action"]?.stringValue)
            return try await host.client.request(action, fields)
        }
        await client.refresh()
        let pending = host.inspection.updating("approval", .string(host.key.uuidString))
        for planner in [false, true] {
            marks.hold(pending, source: source, target: host.binding, planner: planner, in: host.workspace, client: client)
        }
        #expect(marks.ticket(for: source, planner: false, in: host.workspace, client: client) == nil)
        #expect(marks.ticket(for: host.binding, planner: true, in: host.workspace, client: client) == nil)
        let ticket = try #require(marks.ticket(for: source, planner: true, in: host.workspace, client: client))
        let review = try await marks.inspect(ticket, in: host.workspace, client: client)
        #expect(review.page == host.binding && ticket.target.id == host.page)
        #expect(host.actions == ["catalog", "approve"] && host.decisions.isEmpty)
    }

    @Test func reopeningCannotExtendTheLifetimeOrUseAnExpiredReview() async throws {
        let host = try await fixture()
        var now = ContinuousClock.now
        let marks = PageReviewBookmarks(now: { now })
        hold(host, in: marks)
        let ticket = try #require(marks.ticket(for: host.binding, planner: false, in: host.workspace, client: host.client))
        now += .seconds(299)
        hold(host, in: marks)
        #expect(marks.ticket(for: host.binding, planner: false, in: host.workspace, client: host.client) == ticket)
        let review = try await marks.inspect(ticket, in: host.workspace, client: host.client)
        now += .seconds(1)
        #expect(marks.ticket(for: host.binding, planner: false, in: host.workspace, client: host.client) == nil)
        #expect(await marks.decide(review, allow: true, in: host.workspace, client: host.client) == nil)
        let expired = try? await marks.inspect(ticket, in: host.workspace, client: host.client)
        #expect(expired == nil && host.actions == ["catalog", "approve"] && host.decisions.isEmpty)
    }
}
#endif
