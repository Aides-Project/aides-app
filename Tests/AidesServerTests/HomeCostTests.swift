import AidesCore
import Foundation
import Testing
@testable import AidesServer

/// Compare the same in-memory value with Home reconciliation off and on.
/// Does not claim an end-to-end throughput result or exercise user data.
struct HomeCostTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_HOME_COST"] == "1"))
    func largeWorkspace() async throws {
        let f = try await ActionFixture(cloud: false, storageOnly: true)
        defer { f.base.cleanup() }
        try await f.proposeChange()
        var snapshot = await f.latest()
        let archived = (0..<1_000).map { index in
            var chat = Chat(title: "Closed \(index)", role: .task)
            chat.messages = [Message("Synthetic question", role: .user)]
            return chat
        }
        let runs = archived.map { chat in
            var run = Run(chatID: chat.id, input: chat.messages[0], modelID: nil)
            run.status = .failed
            return run
        }
        snapshot.app.chats.insert(contentsOf: archived, at: 0)
        snapshot.runs.insert(contentsOf: runs, at: 0)
        snapshot.context.homeWaiting = [runs.count]
        for _ in 0..<6 { snapshot.app.devices.append(PairedDevice(name: "Another paired client")) }
        let now = Date.now
        snapshot.reconcileHome(now: now, force: true)
        #expect(snapshot.homeAgent?.entries.count == 1)
        let device = f.base.owner
        let origin = try snapshot.homeSnapshot(for: device, now: now)
        var ask = HomeAgentAction(workspaceID: origin.workspaceID, action: .ask)
        ask.question = "Which tasks need my attention?"
        ask.conversationID = UUID()
        let plan = try HomeReplyPlan(ask, in: snapshot, device: device, now: now)
        try #require(!plan.items.isEmpty)
        func run(_ label: String, _ operation: (inout ServerState) throws -> Void) rethrows {
            var trial = snapshot
            var samples = [Double]()
            for i in 0..<33 {
                let start = ContinuousClock.now
                try operation(&trial)
                let elapsed = start.duration(to: .now).components
                if i >= 3 { samples.append(Double(elapsed.seconds) * 1_000 + Double(elapsed.attoseconds) / 1e15) }
            }
            samples.sort()
            print("HomeCost \(label) n=\(samples.count) p50_ms=\(samples[14]) p95_ms=\(samples[28])")
        }
        try run("replyRevalidation") { try plan.check($0, now: now) }
        run("unchanged") { $0.reconcileHome(now: now) }
        run("reconcile") { $0.reconcileHome(now: now, force: true) }
        try run("workspaceWithoutHome") {
            $0.homeAgent = nil
            $0.context.homeWaiting = nil
            $0.revise()
            $0.prepareWorkspaceCommit()
            _ = try $0.workspaceSnapshot()
        }
        try run("workspaceWithHome") {
            $0.revise()
            $0.prepareWorkspaceCommit()
            _ = try $0.workspaceSnapshot()
        }
    }
}
