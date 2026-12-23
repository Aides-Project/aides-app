#if DEBUG
import AidesCore
import Foundation
import Testing
import Vapor
@testable import AidesServer

/// Review the exact proposal from another paired device without changing
/// the origin, execution target, or the queued operation.
func decideFromPeer(_ service: AidesService, task: UUID, proposal: OperationDetails,
                    decision: OperationDecision, origin: UUID, peer: UUID) async throws {
    await #expect {
        _ = try await service.decide(task, input: decision, device: UUID())
    } throws: { ($0 as? Abort)?.status == .unauthorized }
    let review = try await service.operationDetails(task, device: peer)
    try #require(review.originDevice == origin && review.executionDevice == proposal.executionDevice)
    try #require(review.sequence == decision.sequence && review.componentReview == proposal.componentReview)
    _ = try await service.decide(task, input: decision, device: peer)
    await #expect {
        _ = try await service.decide(task, input: decision, device: origin)
    } throws: { ($0 as? Abort)?.status == .conflict }
    let stored = try #require(await service.store.snapshot().components.receipts[decision.id])
    #expect(stored["device"]?.uuid == origin && stored["approver"]?.uuid == peer)
    #expect(stored["executionDevice"]?.uuid == proposal.executionDevice)
}
#endif
