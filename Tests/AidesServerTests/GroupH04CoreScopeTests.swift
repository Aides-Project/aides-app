import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct GroupH04CoreScopeTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func check(_ ledger: inout BotLedger, _ scope: BotScope, at date: Date,
                       status: String, gap: Bool = false, updated: Int = 0) throws {
        let inbox = try ledger.view("inbox", scope: scope, input: .object([:]), now: date)
        let widget = ledger.widgetStatus(scope, sendGranted: true, now: date)
        for result in [inbox, widget] {
            #expect(result["status"] == .string(status))
            #expect(result["gap"] == .bool(gap))
            #expect(result["updated"] == .int(updated))
        }
        if updated == 0 {
            #expect(inbox["messages"] == .array([]))
            #expect(inbox["proposals"] == .array([]))
        }
    }

    @Test(arguments: ["discord", "telegram"])
    func inboxRequiresLiveAreaAndMatchingConnection(_ platform: String) throws {
        let scope = GroupH04CoreTests().scope(platform)
        let id = UUID()
        var ledger = BotLedger()
        ledger.bindings[id] = .init(id: id, scope: scope, peer: .init(sender: "11", chat: "11", guild: nil),
                                    since: now, muted: false, consent: false)
        ledger.streams[scope.key] = .init(key: scope.key, connection: scope.connection, generation: scope.generation,
            checkpoint: .init(value: "private", gap: true), status: "conflict", updated: now)
        try check(&ledger, scope, at: now, status: "conflict", gap: true, updated: 1_800_000_000)
        let area = UUID()
        func other(_ connection: UUID, _ generation: UUID) -> BotScope {
            BotScope(workspace: scope.workspace, area: area, installation: scope.installation,
                     connection: connection, generation: generation, platform: platform, bot: scope.bot)
        }
        let unbound = other(scope.connection, scope.generation)
        try check(&ledger, unbound, at: now, status: "offline")
        for target in [other(UUID(), scope.generation), other(scope.connection, UUID())] {
            let binding = UUID()
            ledger.bindings[binding] = .init(id: binding, scope: target, peer: .init(sender: "13", chat: "13", guild: nil),
                                             since: now, muted: false, consent: false)
            try check(&ledger, target, at: now, status: "connecting")
            ledger.bindings[binding] = nil
        }
        ledger.challenges = [.init(scope: unbound, digest: Data(), issued: now, expires: now.addingTimeInterval(1))]
        try check(&ledger, unbound, at: now, status: "conflict", gap: true, updated: 1_800_000_000)
        try check(&ledger, unbound, at: now.addingTimeInterval(1), status: "offline")
        let proposal = UUID()
        ledger.proposals[proposal] = .init(id: proposal, scope: unbound, peer: .init(sender: "13", chat: "13", guild: nil),
                                          consent: false, expires: now.addingTimeInterval(2))
        try check(&ledger, unbound, at: now.addingTimeInterval(1), status: "conflict", gap: true, updated: 1_800_000_000)
        try check(&ledger, unbound, at: now.addingTimeInterval(2), status: "offline")
        _ = try ledger.view("unbind", scope: scope, input: .object(["binding": .id(id)]), now: now)
        try check(&ledger, scope, at: now, status: "offline")
    }

    @Test(arguments: ["discord", "telegram"])
    func offlineGapUsesTheSameBoundaryAndAllowlistAsWidget(_ platform: String) throws {
        let scope = GroupH04CoreTests().scope(platform)
        var ledger = BotLedger()
        let id = UUID()
        ledger.bindings[id] = .init(id: id, scope: scope, peer: .init(sender: "11", chat: "11", guild: nil),
                                    since: now, muted: false, consent: false)
        ledger.streams[scope.key] = .init(key: scope.key, connection: scope.connection, generation: scope.generation,
                                          status: "ready", lease: UUID(), updated: now)
        let deadline = now.addingTimeInterval(BotLedger.retention)
        try check(&ledger, scope, at: deadline.addingTimeInterval(-1), status: "offline", updated: 1_800_000_000)
        try check(&ledger, scope, at: deadline, status: "offline", gap: true, updated: 1_800_000_000)
        ledger.streams[scope.key]?.status = "private"
        try check(&ledger, scope, at: now, status: "offline", updated: 1_800_000_000)
    }
}
