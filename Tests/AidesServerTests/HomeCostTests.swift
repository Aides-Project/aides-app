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

extension HomeCostTests {
    /// Real admitted queue in memory. The two arms have identical tasks,
    /// answers and visible references. Only the aggregate protection differs.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_HOME_COST"] == "1"))
    func aggregateHistory() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        var state = await f.service.store.snapshot()
        let workspace = try #require(state.workspaceID)
        var board = state.devices ?? DeviceBoard()
        board.host = f.owner
        state.devices = board
        let input = NewMessage(text: "Prepare a sketch", modelID: f.model.id, approveCloud: false,
            cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil,
            toolkitResourceID: nil, toolkitMailAccountID: nil)
        for i in 0..<1000 {
            var chat = Chat(title: "Sketch \(i) batch\(i % 6)", role: .task)
            chat.modelID = f.model.id
            let user = Message(input.text, role: .user)
            chat.messages.append(user)
            state.app.chats.append(chat)
            let scope = try state.resolve(chat)
            try state.enqueueMessage(user, input: input, replyID: UUID(), deviceID: i % 4 == 0 ? f.peer : f.owner, scope: scope,
                                     model: f.model, hostInfo: f.service.host.deviceDescription)
            state.revise()
        }
        state.prepareWorkspaceCommit()
        let empty = try state.workspaceSnapshot().count
        var sizes: [Int] = []
        for _ in 0..<6 {
            var ask = HomeAgentAction(workspaceID: workspace, action: .ask)
            ask.conversationID = UUID()
            for text in ["Which tasks are queued?", "How many in total?", "Next page", "What else?"] {
                ask.question = text
                let plan = try HomeReplyPlan(ask, in: state, device: f.peer, now: .now)
                try #require(plan.page.totalMatches == 1000 && plan.tasks.count == 8)
                try plan.save(plan.answer(interpretation: nil).text, in: &state, now: .now)
                if sizes.count < 4 { sizes.append(try state.workspaceSnapshot().count - empty) }
            }
        }
        state.prepareWorkspaceCommit()
        var before = state
        let records = try #require(state.homeAgent?.conversations)
        try #require(records.count == 6 && records.allSatisfy { $0.totals?.count == 1 })
        for i in records.indices { before.homeAgent?.conversations[i].totals = [:] }
        let base = try before.workspaceSnapshot().count
        let current = try state.workspaceSnapshot().count
        print("HomeAggregate bytes none=\(empty) firstFourDeltas=\(sizes) visibleOnly=\(base) tracked=\(current) difference=\(current - base)")
        func time(_ label: String, _ seed: ServerState, _ operation: (inout ServerState) throws -> Void) rethrows {
            var trial = seed
            var samples: [Double] = []
            for i in 0..<33 {
                let start = ContinuousClock.now
                try operation(&trial)
                let delta = start.duration(to: .now).components
                if i >= 3 { samples.append(Double(delta.seconds) * 1000 + Double(delta.attoseconds) / 1e15) }
            }
            samples.sort()
            print("HomeAggregate \(label) n=30 p50_ms=\(samples[14]) p95_ms=\(samples[28])")
        }
        var one = state
        one.homeAgent?.conversations = Array(records.prefix(1))
        var different = state
        for (i, record) in records.enumerated() {
            var ask = HomeAgentAction(workspaceID: workspace, action: .ask)
            ask.conversationID = record.value.id
            ask.question = i % 2 == 0 ? "List tasks from this device" : "List tasks from the host"
            let plan = try HomeReplyPlan(ask, in: different, device: f.peer, now: .now)
            let expected = i % 2 == 0 ? 250 : 750
            try #require(plan.page.totalMatches == expected, "source group \(i) resolved \(plan.page.unresolvedDevice)")
            try plan.save(plan.answer(interpretation: nil).text, in: &different, now: .now)
        }
        var unique = state
        unique.homeAgent?.conversations = []
        for i in 0..<6 {
            var ask = HomeAgentAction(workspaceID: workspace, action: .ask)
            ask.conversationID = UUID()
            ask.question = "Which queued tasks match batch\(i)?"
            let plan = try HomeReplyPlan(ask, in: unique, device: f.peer, now: .now)
            let expected = i < 4 ? 167 : 166
            try #require(plan.page.totalMatches == expected)
            try plan.save(plan.answer(interpretation: nil).text, in: &unique, now: .now)
        }
        var cleared = different
        try cleared.applyHomeAction(.init(workspaceID: workspace, action: .clear), device: f.peer, now: .now)
        for (label, source) in [("visibleOnly", before), ("tracked", state), ("one", one),
                                ("different", different), ("unique", unique), ("cleared", cleared)] {
            let bytes = try source.workspaceSnapshot()
            print("HomeAggregate", label, "bytes", bytes.count)
            time(label + "-reconcile", source) {
                $0.revise()
                $0.prepareWorkspaceCommit()
            }
            try time(label + "-write", source) {
                $0.revise()
                $0.prepareWorkspaceCommit()
                _ = try $0.workspaceSnapshot()
            }
            try time(label + "-read", source) { _ = try $0.homeSnapshot(for: f.peer, now: .now) }
        }
    }
}
