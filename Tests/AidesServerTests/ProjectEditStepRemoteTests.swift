import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct ProjectEditStepRemoteTests {
    /// The real helper writes the resource copy. The second step is reviewed
    /// and folds into the first summary row. A history read must not release
    /// the wait early, and the folded result must release it exactly once.
    @Test func remoteReviewAndReplayUseSpecificStepEvenWhenSummaryFolds() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let session = try await RemoteProjectEditRunTests.Session(f, mode: .direct)
        let store = f.service.store, gateway = session.gateway, run = session.claim.run.id
        let folder = f.root.appending(path: "other/Project")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appending(path: "daily.md")
        try Data("Day 1. Untouched".utf8).write(to: file)
        let device = try await RemoteProjectEditRelayRunTests.Device(f, session, folder: folder)
        let listener = Task { try await device.listen() }
        do {
            func submit(_ step: Int, forceReview: Bool) async throws -> ProjectEditPlan? {
                let offer = try await gateway.projectToolOffer(claim: session.claim, model: f.model, store: store)
                let path = "daily.md", operation = try ProjectToolEdit.operation(run: run, step: step)
                let id = try OperationGateway.operationID(TaskBasis.fingerprint([operation.uuidString, path]))
                let input = ProjectEditInput(id: id, kind: .modify, name: path, text: "Day \(step + 2). Untouched")
                let edit = ProjectToolEdit(input: input, offered: try #require(offer.files.first).target,
                                           destination: nil, forceReview: forceReview)
                return try await gateway.runProjectEdits(claim: session.claim, model: f.model, store: store,
                                                         operation: operation, commands: [edit], step: step)
            }
            let first = try #require(try await submit(0, forceReview: false))
            #expect(first.items.first?.status == .verified)
            await #expect(throws: ApprovalWait.self) { try await submit(1, forceReview: true) }
            let pending = try await store.routedEditResult(run, device: f.peer).summary
            let review = try #require(pending.reviews.first)
            #expect(review.id == (try ProjectToolEdit.operation(run: run, step: 1)))
            #expect(await store.snapshot().runs.last?.status == .waiting)
            #expect(try Data(contentsOf: file) == Data("Day 2. Untouched".utf8))
            let request = ProjectEditReviewRequest(revision: pending.revision, id: review.id,
                fingerprint: review.fingerprint, sequence: review.sequence, selected: review.selected)
            let saved = try await store.routedEditResult(run, device: f.peer, command: .decide(request)).summary
            #expect(saved.files.map(\.operation) == [first.id])
            let resumed = try #require(try await store.claimQueuedReply())
            let replay = try await gateway.runProjectEdits(claim: resumed, model: f.model, store: store,
                                                          operation: review.id, commands: nil, step: 1)
            #expect(replay?.items.map(\.status) == [.verified])
            #expect(try Data(contentsOf: file) == Data("Day 3. Untouched".utf8))
            listener.cancel()
            #expect(try await listener.value == 2)
        } catch {
            listener.cancel()
            _ = await listener.result
            throw error
        }
    }
}
