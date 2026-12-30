#if DEBUG
import AidesCore
@testable import AidesServer
import Foundation
import Testing

@Suite(.serialized, .enabled(if: RealComponentFixture.enabled))
struct SubagentReadScopeTests {
    @Test(arguments:[true,false],Flagship.Package.allCases)
    func oneReadKeepsTheFrozenMenuAndItsAttribution(_ solo: Bool, _ selected: Flagship.Package) async throws {
        for question in ["Check Notes and Tasks for Kite.", "只读另一张表", "Continue."] {
            // Request one column from one list in solo mode. In team mode
            // request both if offered, so a leaked sibling cannot go unnoticed.
            let columns: [Flagship.Package:String] = solo ? [selected:"title"] : [.notes:"title",.tasks:"title"]
            let check = ColumnChecks(columns,grants:[selected],solo:solo)
            let result = try await SubagentFixture.run(question,grants:selected.rawValue,solo:solo) {
                try await check.receive($0)
            }
            let scope = try #require(result.listScope)
            let visible: Set<Flagship.Package> = solo ? Set(Flagship.Package.allCases) : [selected]
            #expect(scope.defaultTools == solo && scope.lists == visible.map(\.rawValue).sorted())
            let menus = await check.menus
            #expect(!menus.isEmpty && menus.allSatisfy { $0 == visible })
            #expect(await check.proposed == [selected])
            #expect(result.status == .completed && result.receipts.map(\.package) == [selected.rawValue])
            let delivered = await check.delivered
            let child = await check.child
            #expect(delivered == [selected:[.string("Kite")]])
            #expect(solo ? child.isEmpty : child == delivered)
            let jobs = result.calls.compactMap { $0.subagent?.id }
            #expect(jobs.count == (solo ? 0 : 1))
        }
    }

    enum Mode: CaseIterable, Sendable { case ordinary, team, messageOnly }

    @Test(arguments: Mode.allCases)
    func namesNeverReadByThemselves(_ mode: Mode) async throws {
        let ordinary = mode == .ordinary
        let isolated = mode == .messageOnly
        let solo = mode != .team
        // Stop on the ordinary menu, probe both names for a team with
        // no grants, and require no menu at all for message-only.
        let check = ColumnChecks(mode == .team ? [.notes:"body",.tasks:"status"] : [:], grants: [], solo: solo)
        let result = try await SubagentFixture.observe("Check Notes and Tasks.", grants:"none",solo:solo,
            clock:.init(),noLookup:isolated,messageOnly:isolated) { data, _ in
            if isolated {
                var request = URLRequest(url: URL(fileURLWithPath: "/"))
                request.httpBody = data
                let frame = try Flagship.Frame(request)
                try #require(frame.offers.isEmpty && frame.blocks.allSatisfy { $0.kind != .reference })
            }
            return .text(try await check.receive(data))
        }
        let scope = try #require(result.listScope)
        #expect(scope.defaultTools == ordinary && scope.messageOnly == isolated)
        #expect(scope.lists == (ordinary ? ["notes","tasks"] : []))
        let menus = await check.menus
        #expect(menus == (ordinary ? [Set(Flagship.Package.allCases)] : []))
        #expect(result.status == .completed && result.answer == "Reviewed.")
        #expect(result.calls.map(\.purpose) == (isolated ? [.reply] : [.lookup,.reply]))
        #expect(result.receipts.isEmpty && result.calls.allSatisfy { $0.subagent == nil })
        #expect(await check.proposed.isEmpty)
        #expect(await check.delivered.isEmpty)
    }
}
#endif
