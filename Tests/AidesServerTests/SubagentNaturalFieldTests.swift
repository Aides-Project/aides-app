#if DEBUG
import AidesCore
@testable import AidesServer
import Foundation
import Testing

@Suite(.serialized, .enabled(if: RealComponentFixture.enabled))
struct SubagentNaturalFieldTests {
    @Test(arguments:[false,true], ["Compare both lists.", "查一下优先级和正文。", "Describe status and tags."])
    func fieldIsChosenByProposalNotLiteralWording(_ solo: Bool, _ question: String) async throws {
        for columns: [Flagship.Package:String] in [[.tasks:"priority",.notes:"body"],[.tasks:"due",.notes:"tags"]] {
            let check = ColumnChecks(columns,grants:[.tasks,.notes],solo:solo)
            let result = try await SubagentFixture.run(question,solo:solo) { try await check.receive($0) }
            #expect(result.status == .completed && result.receipts.map(\.package).sorted() == ["notes","tasks"])
            let delivered = await check.delivered
            let child = await check.child
            #expect(delivered.count == 2)
            #expect(solo ? child.isEmpty : child == delivered)
            #expect(Set(result.calls.compactMap { $0.subagent?.id }).count == (solo ? 0 : 2))
        }
    }

    @Test(arguments:[SubagentFixture.Route.subscription,.openai],[false,true])
    func activeStopDoesNotDispatchAnotherRead(_ billing: SubagentFixture.Route, split: Bool) async throws {
        let check = ColumnChecks([.tasks:"priority",.notes:"body"],grants:[.tasks,.notes],solo:true,split:split)
        let result = try await SubagentFixture.observe("Review the records.",grants:"both",solo:true,clock:.init(),
                                                       billing:billing) { data,_ in
            .text(try await check.receive(data,stream:billing == .subscription))
        }
        #expect(result.status == .completed)
        #expect(result.receipts.map(\.package).sorted() == ["notes","tasks"])
        #expect(await check.delivered == [.tasks:[.string("high")],.notes:[.string("Quartz")]])
    }
}
#endif
