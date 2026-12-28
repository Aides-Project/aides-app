import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct HomeEventReviewTests {
    @Test func onlyTheDisplayedUnexpiredOperationCanBeLinked() {
        let workspace = UUID(), task = UUID(), id = UUID()
        let now = Date(timeIntervalSince1970: 500)
        let digest = String(repeating: "a", count: 64)
        let review: ComponentJSON = .object([
            "operation": .string("post"), "target": .string("service"),
            "effects": .array([.string("outbound")]), "arguments": .string("{}")
        ])
        let row: ComponentJSON = .object([
            "operationID": .string(id.uuidString), "timestamp": .number(500),
            "digest": .string(digest), "review": review,
            "summary": .string("post\noutbound\nservice\n\n\n{}")
        ])
        let target = HomeEventReference(workspace: workspace, task: task, receipt: id, digest: digest,
            sequence: 4, linked: nil, eventVersion: nil, startsAt: nil)
        var details = OperationDetails(entries: [], sequence: 4, componentReview: row)
        #expect(details.reviewedHomeEvent(workspace: workspace, task: task, at: now) == nil)
        details.homeEvent = target
        #expect(details.reviewedHomeEvent(workspace: workspace, task: task, at: now) == target)
        #expect(details.reviewedHomeEvent(workspace: UUID(), task: task, at: now) == nil)
        #expect(details.reviewedHomeEvent(workspace: workspace, task: UUID(), at: now) == nil)
        #expect(details.reviewedHomeEvent(workspace: workspace, task: task, at: now.addingTimeInterval(300)) == nil)
        details.componentReview = row.updating("operationID", .string(UUID().uuidString))
        #expect(details.reviewedHomeEvent(workspace: workspace, task: task, at: now) == nil)
        details.componentReview = row.updating("digest", .string(String(repeating: "b", count: 64)))
        #expect(details.reviewedHomeEvent(workspace: workspace, task: task, at: now) == nil)
        var next = OperationDetails(entries: [], sequence: 5, componentReview: row)
        next.homeEvent = target
        #expect(next.reviewedHomeEvent(workspace: workspace, task: task, at: now) == nil)
    }
}
