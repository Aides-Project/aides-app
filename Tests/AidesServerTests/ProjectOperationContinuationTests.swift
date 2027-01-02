import AidesCore
import AidesExecution
import Foundation
import Testing
@testable import AidesServer

struct ProjectOperationContinuationTests {
    private func submit(_ f: OperationFixture, legacy: Bool) async throws {
        let binding = try #require(await f.service.store.snapshot().chatState.projects.first?.checkBinding)
        let intent = ProjectIntent(binding: binding.id, policy: nil, runCheck: true, report: "result.md")
        let text = "Run check.sh and create result.md."
        let input = NewMessage(text: text, modelID: f.model.id, approveCloud: false,
            cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil,
            toolkitResourceID: nil, toolkitMailAccountID: nil, operation: intent)
        if !legacy {
            _ = try await f.service.message(in: f.chat.id, input: input, deviceID: f.owner)
            return
        }
        // Only the private version marker differs. Seed the old seal before
        // admission so the real ledger, reboot and resume checks all run.
        try await f.service.store.update { state in
            let current = try Policy().freeze(intent, chat: f.chat, model: f.model, in: state, reviewer: nil)
            let old = ProjectAuthority(version: 1, project: current.project, area: current.area, grant: current.grant,
                setting: current.setting, intent: intent, operations: current.operations, reviewer: current.reviewer)
            let message = Message(text, role: .user)
            state.app.chats[0].messages.append(message)
            state.app.chats[0].modelID = f.model.id
            let scope = try state.resolve(state.app.chats[0])
            try state.enqueueMessage(message, input: input, replyID: UUID(), deviceID: f.owner, scope: scope,
                                     model: f.model, hostInfo: .init(family: .mini), projectWork: old)
            state.revise()
        }
    }

    @Test(arguments: [false, true])
    func interruptedStartsDoNotConsumeAnApproval(legacy: Bool) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        try await submit(f, legacy: legacy)
        let service = f.service
        for start in 1...6 {
            let claim = try #require(try await service.store.claimQueuedReply())
            let book = try await service.store.operationBook(claim)
            try #require(book.attempts == start && book.entries.isEmpty && book.reservedSeconds == 0)
            try await service.store.update { state in
                try state.stopReply(claim, status: .waiting, reason: "interrupted")
            }
            if start < 6 {
                let page = try await service.taskProgress(claim.run.id, after: 0, deviceID: f.peer)
                let sequence = try #require(page.summary?.sequence)
                _ = try await service.resumeTask(claim.run.id, after: sequence, deviceID: f.peer)
            }
        }
        let reopened = try await AidesService(host: service.host)
        let state = await reopened.store.snapshot()
        let run = try #require(state.runs.first)
        let task = run.id
        let pin = try #require(state.context.requests[task])
        let plan = try #require(pin.projectWork)
        try #require(plan.version == (legacy ? 1 : 2) && pin.editIntent == nil)
        try run.checkAuthority(pin)
        #expect(plan.acceptsUsage(attempts: 6, reservedSeconds: 60))
        #expect(plan.acceptsUsage(attempts: 6, reservedSeconds: 61) == !legacy)
        var swapped = pin
        swapped.projectWork = ProjectAuthority(version: legacy ? 2 : 1, project: plan.project, area: plan.area,
            grant: plan.grant, setting: plan.setting, intent: plan.intent, operations: plan.operations, reviewer: plan.reviewer)
        #expect(throws: StorageError.self) { try run.checkAuthority(swapped) }
        let page = try await reopened.taskProgress(task, after: 0, deviceID: f.peer)
        let wait = try #require(page.summary)
        try #require(wait.status == .waiting)
        await #expect(throws: (any Error).self) {
            try await reopened.resumeTask(task, after: wait.sequence - 1, deviceID: f.peer)
        }
        await #expect(throws: (any Error).self) {
            try await reopened.resumeTask(task, after: wait.sequence, deviceID: UUID())
        }
        if legacy {
            await #expect(throws: (any Error).self) {
                try await reopened.resumeTask(task, after: wait.sequence, deviceID: f.peer)
            }
            #expect(try await reopened.store.claimQueuedReply() == nil)
            return
        }
        _ = try await reopened.resumeTask(task, after: wait.sequence, deviceID: f.peer)
        let claim = try #require(try await reopened.store.claimQueuedReply())
        let gateway = ModelGateway(host: reopened.host, store: reopened.store, chatGPT: reopened.chatGPT,
                                   localModels: reopened.localModels, client: ModelClient())
        let runtime = AgentRuntime(claim, gateway: gateway, notifications: ReplyNotifications(),
                                   registry: .init(workspace: reopened.host.directory), useLoop: true)
        try #require(await runtime.run() == .waiting)
        let pending = try await reopened.operationDetails(task, device: f.peer)
        try #require(pending.entries.map(\.status) == [.verified, .pending])
        let entry = try #require(pending.entries.last)
        let sequence = try #require(pending.sequence)
        let decision = OperationDecision(id: entry.id, fingerprint: entry.fingerprint, sequence: sequence, approve: true)
        await #expect(throws: (any Error).self) {
            try await reopened.resumeTask(task, after: sequence, deviceID: f.owner)
        }
        _ = try await reopened.decide(task, input: decision, device: f.peer)
        await #expect(throws: (any Error).self) { try await reopened.decide(task, input: decision, device: f.peer) }
        let approved = try #require(try await reopened.store.claimQueuedReply())
        let book = try await reopened.store.operationBook(approved)
        #expect(book.attempts == 8 && book.reservedSeconds == 1)
        #expect(book.current?.status == .approved && book.current?.operation.id == entry.id)
        _ = try await reopened.cancelTask(task, deviceID: f.owner)
        let final = try await reopened.operationDetails(task, device: f.peer)
        #expect(final.entries.map(\.status) == [.verified, .denied])
        #expect(!FileManager.default.fileExists(atPath: f.folder.appending(path: "result.md").path))
    }

    @Test func repeatedReadReservationsNeverAuthorizeDuplicateEffects() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        try await submit(f, legacy: false)
        let claim = try #require(try await f.service.store.claimQueuedReply())
        let state = await f.service.store.snapshot()
        let pin = try #require(state.context.requests[claim.run.id])
        let plan = try #require(pin.projectWork)
        let gateway = OperationGateway(registry: .init(workspace: f.service.host.directory))
        var book = try await f.service.store.operationBook(claim)
        // Exercise only the journal state machine, without launching a script.
        var read = try gateway.proposal(plan.operations[0], pin: pin, book: book, state: state).record
        for _ in 0..<61 { try book.set(read, in: plan) }
        #expect(book.entries.count == 1 && book.reservedSeconds == 61)
        read.finish(.verified, reason: "verified")
        try book.set(read, in: plan)
        let effect = try gateway.proposal(plan.operations[1], pin: pin, book: book, state: state).record
        try book.set(effect, in: plan)
        #expect(throws: CheckpointError.self) { try book.set(effect, in: plan) }
        #expect(book.entries.count == 2 && book.reservedSeconds == 73)
        #expect(!plan.acceptsUsage(attempts: -1, reservedSeconds: 0))
        #expect(!plan.acceptsUsage(attempts: 0, reservedSeconds: -1))
        book.attempts = Int.max
        #expect(!book.canStart(in: plan))
    }

    @Test func onlyArchivedEditsUseTheOriginalFragmentAndWriteContracts() async throws {
        let names = ["a.md", "b.md", "c.md", "d.md"]
        try await checkOrdinaryProjectRequests(["Edit a.md, b.md, c.md and d.md in nine steps."])
        let f = try await OperationFixture()
        defer { f.cleanup() }
        for name in names {
            try Data(repeating: 65, count: 512).write(to: f.folder.appending(path: name))
        }
        // Tool explicitly restores a historical edit seal in the test store.
        let tool = try await ProjectEditToolGatewayTests.Tool(f, directive: .files(.modify, names))
        let offer = try await tool.gateway.projectToolOffer(claim: tool.claim, model: f.model, store: f.service.store)
        let window = ProjectToolWindow(width: 128, offsets: [:])
        func request(_ refs: [String]) throws -> [String: Int]? {
            let rows = refs.map { ["ref": $0, "offset": "0"] }
            let wire = try JSONSerialization.data(withJSONObject: ["offer": offer.nonce, "read": rows] as [String: Any])
            return try window.request(String(decoding: wire, as: UTF8.self), offer: offer)
        }
        #expect(try request(["F1", "F2", "F3"])?.count == 3)
        #expect(try request(["F4"])?.count == 1)
        #expect(throws: ProjectToolProposal.Invalid.self) { try request(["F1", "F2", "F3", "F4"]) }
        #expect(throws: ProjectIO.self) { try ProjectToolEdit.operation(run: tool.claim.run.id, step: 8) }
    }
}
