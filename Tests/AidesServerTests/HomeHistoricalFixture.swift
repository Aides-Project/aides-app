import AidesCore
import Foundation
import Testing
@testable import AidesServer

/// Recreates old *data*, not the retired query parser. Every displayed
/// reference and authorization comes from the live host projection.
extension ServerState {
    mutating func fixtureHomeReceipt(_ page: HomeOverviewPage, id: UUID, owner: UUID,
                                     question: String = "Archived list") throws {
        let workspace = try #require(workspaceID)
        var ledger = homeAgent ?? HomeAgentLedger(workspace: workspace)
        let existing = ledger.conversations.first { $0.value.id == id }
        var record = existing ?? .init(owner: owner, value: .init(id: id))
        try #require(record.owner == owner)
        let rows = page.rows.compactMap(\.task)
        var turn = HomeAgentConversation.Turn(question: question,
            answer: page.lines(chinese: false, forModel: false).joined(separator: "\n"))
        if !rows.isEmpty { turn.tasks = rows.map(\.reference) }
        var access = record.taskAccess ?? [:]
        for row in rows {
            context.homeRunOffsets[row.reference.taskID] = row.offset
            access[row.reference.version] = row.authorization
        }
        record.taskAccess = access
        record.rememberAggregate(page, chinese: false, offsets: &context.homeRunOffsets)
        record.overviewScope = page.scope
        let index = record.value.turns.count
        record.overviewCursor = page.scope.map { _ in
            .init(search: index, page: index, shown: rows.count, exceptions: false,
                  restrictions: page.restrictions)
        }
        record.value.turns.append(turn)
        ledger.conversations.removeAll { $0.value.id == id }
        ledger.conversations.insert(record, at: 0)
        homeAgent = ledger
        revise()
    }
}

extension AidesService {
    func fixtureHomeHistory(_ action: HomeAgentAction, device: UUID,
                            tasks: [UUID]? = nil) async throws -> HomeAgentSnapshot {
        let id = try #require(action.conversationID)
        try await store.update { state in
            let ids = tasks ?? state.runs.reversed().map(\.id)
            let rows = try ids.map { key in
                let index = try #require(state.homeRunOffset(key))
                let task = try #require(state.homeOverviewTask(at: index, device: device, now: .now))
                return HomeOverviewRow(item: nil, task: task)
            }
            try state.fixtureHomeReceipt(.init(.progress, rows: rows), id: id, owner: device,
                                         question: action.question ?? "")
        }
        return try await homeSnapshot(device)
    }
}
