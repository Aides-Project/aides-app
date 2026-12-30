#if DEBUG
import AidesCore
@testable import AidesServer
import Foundation
import Testing

@Suite(.serialized, .enabled(if: RealComponentFixture.enabled))
struct SubagentReadScopeTests {
    @Test(arguments:[true,false],Flagship.Package.allCases)
    func unavailableTableCannotAppearInEitherMenu(_ solo: Bool, _ selected: Flagship.Package) async throws {
        for question in ["Check Notes and Tasks for Kite.", "只读另一张表", "Continue."] {
            let check = ColumnChecks([.notes:"title",.tasks:"title"],grants:[selected],solo:solo)
            let result = try await SubagentFixture.run(question,grants:selected.rawValue,solo:solo) {
                try await check.receive($0)
            }
            #expect(result.status == .completed && result.receipts.map(\.package) == [selected.rawValue])
            #expect(await check.delivered == [selected:[.string("Kite")]])
            let jobs = result.calls.compactMap { $0.subagent?.id }
            #expect(jobs.count == (solo ? 0 : 1))
        }
    }

    @Test(arguments:[false,true])
    func noGrantDoesNotReadEvenWithCompleteNames(_ solo: Bool) async throws {
        let check = ColumnChecks([.notes:"body",.tasks:"status"],grants:[],solo:solo)
        let result = try await SubagentFixture.run("Check Notes and Tasks.",grants:"none",solo:solo) {
            try await check.receive($0)
        }
        #expect(result.receipts.isEmpty && result.calls.allSatisfy { $0.subagent == nil })
        #expect(await check.proposed.isEmpty)
    }
}
#endif
