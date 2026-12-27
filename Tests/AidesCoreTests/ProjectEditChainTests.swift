import AidesCore
import Foundation
import Testing

struct ProjectEditChainTests {
    @Test func ambiguousOrCrossRunContinuationsCannotHideIntermediateBytes() {
        let run = UUID(), project = UUID(), target = UUID()
        func plan(_ before: String, _ after: String, in task: UUID) -> ProjectEditPlan {
            let item = ProjectEditItem(id: UUID(), kind: .modify, name: "a.txt", destination: nil,
                                       before: before, after: after, beforeDigest: "same", afterDigest: "same",
                                       beforeBytes: before.utf8.count, afterBytes: after.utf8.count, status: .verified)
            return .init(id: UUID(), run: task, project: project, device: target, undoOf: nil, expires: .now,
                         recoveryExpires: .now, sequence: 1, fingerprint: "", items: [item])
        }
        let first = plan("old", "x\ny", in: run)
        func join(_ next: ProjectEditPlan, copies: Int = 1) -> [ProjectEditChain] {
            var history = ProjectEditHistory(plans: [first, next])
            history.continuations = Array(repeating: .init(from: .init(planID: first.id, itemID: first.items[0].id),
                                                         to: .init(planID: next.id, itemID: next.items[0].id)),
                                          count: copies)
            return history.chains
        }
        let last = plan("x\ny", "new", in: run)
        let net = join(last)
        #expect(net.count == 1)
        #expect(net.first?.additions == 1)
        #expect(net.first?.deletions == 1)
        #expect(join(last, copies: 2).count == 2)
        #expect(join(plan("x\ny", "new", in: UUID())).count == 2)
        #expect(join(plan("x\ry", "new", in: run)).count == 2)
    }
}
