import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct HomeApprovalOpeningTests {
    @Test func retainOnlyTheSamePendingReviewAcrossUnrelatedWorkspaceRevisions() throws {
        let host = Workspace(preview: true)
        host.isConnected = true
        let session = try #require(ChatSession(host))
        let workspace = UUID(), task = UUID(), origin = UUID(), chat = UUID(), attempt = UUID()
        let now = Date(timeIntervalSince1970: 500)
        func key(_ revision: Int, sequence: Int = 4, otherAttempt: Bool = false,
                 archived: Bool = false, status: WorkStatus = .waiting) -> ProjectOperationRow.Key {
            .init(run: task, origin: origin, workspace: workspace, chat: chat, archived: archived,
                  revision: revision, session: session, status: status, updated: now, sequence: sequence,
                  attemptID: otherAttempt ? UUID() : attempt, binding: nil, approval: nil, refresh: 0)
        }
        let id = UUID(), digest = String(repeating: "a", count: 64)
        let row: ComponentJSON = .object([
            "operationID": .string(id.uuidString), "timestamp": .number(500), "digest": .string(digest),
            "summary": .string("post\noutbound\nservice\n\n\n{}"),
            "review": .object(["operation": .string("post"), "target": .string("service"),
                                "effects": .array([.string("outbound")]), "arguments": .string("{}")])
        ])
        let details = OperationDetails(entries: [], sequence: 4, componentReview: row)
        let route = ProjectOperationRow.Opening(key: key(1), receipt: id)
        // An "open" acknowledgement can arrive before the review response.
        #expect(route.expanded(for: key(2), at: now))
        let shown = try #require(route.accepting(details, for: key(2), at: now))
        // A paired read changes the fetch key. It must not dismiss the review
        // or let actions use details fetched under the old revision.
        #expect(shown.key != key(3) && shown.expanded(for: key(3), at: now))
        #expect(shown.accepting(details, for: key(3), at: now)?.key == key(3))
        #expect(!shown.expanded(for: nil, at: now))
        #expect(!shown.expanded(for: key(3, sequence: 5), at: now))
        #expect(!shown.expanded(for: key(3, otherAttempt: true), at: now))
        #expect(!shown.expanded(for: key(3, archived: true), at: now))
        #expect(!shown.expanded(for: key(3, status: .completed), at: now))
        #expect(!shown.expanded(for: key(3), at: now.addingTimeInterval(300)))
        var changed = details
        changed.componentReview = row.updating("operationID", .string(UUID().uuidString))
        #expect(route.accepting(changed, for: key(2), at: now) == nil)
        changed.componentReview = row.updating("digest", .string(String(repeating: "b", count: 64)))
        #expect(shown.accepting(changed, for: key(3), at: now) == nil)
        changed.componentReview = nil
        #expect(shown.accepting(changed, for: key(3), at: now) == nil)
        let manual = ProjectOperationRow.Opening(key: key(1))
        #expect(manual.accepting(details, for: key(1), at: now)?.expanded(for: key(2), at: now) == true)
    }
}
