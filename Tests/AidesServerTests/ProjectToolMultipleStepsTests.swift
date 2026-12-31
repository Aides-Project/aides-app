import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Foundation
import Testing

/// Only inference is scripted. Requests go through admission, the task queue,
/// model dispatch, the project tool and the durable results / reversal APIs.
struct ProjectToolMultipleStepsTests {
    private static let question = "Edit a.md to replace one with 1, two with 2 and three with 3."
    private static let edits = [("one", "1"), ("two", "2"), ("three", "3")]

    private static func bytes(_ line: String) -> Data {
        Data("\u{feff}Reading notes\r\nPreserve this header.\r\n\(line)\r\n保留手工改动和末行".utf8)
    }

    private struct Turn: Sendable {
        let f: OperationFixture
        let library: LocalModelLibrary
        let input: NewMessage
        let claim: ClaimedReply

        init(_ f: OperationFixture, question: String, names: [String] = ["a.md"],
             mode: ProjectEditMode = .direct, checkExit: Int? = nil) async throws {
            self.f = f
            try await f.registerResourceHost()
            for name in names {
                try bytes("one two three").write(to: f.folder.appending(path: name), options: .withoutOverwriting)
            }
            let service = f.service
            var operation: ProjectIntent?
            if let checkExit {
                // The check only runs the authorized isolated script copy.
                let previous = try #require(await service.store.snapshot().checkFolders?[f.project.id]?.binding.id)
                let script = "printf 'expected the second numeral\\n'\nexit \(checkExit)\n"
                try Data(script.utf8).write(to: f.folder.appending(path: "check.sh"))
                let choice = ProjectFolderChoice(project: f.project.id, area: try #require(f.project.areaID),
                    device: f.owner, folder: f.folder, platform: .trustedMac, canReport: false, previous: previous)
                let ticket = try choice.stage(in: service.host.directory)
                _ = try await service.setFolder(f.project.id, change: .init(ticket: ticket), device: f.owner)
                let app = try await service.setApproval(f.chat.id,
                    change: .init(mode: .full, previous: nil, confirmed: true), device: f.owner)
                let check = try #require(app.projects.first?.checkBinding)
                operation = .init(binding: check.id, policy: app.chats.first?.approval?.version, runCheck: true)
            }
            let root = try ComponentFilePin.choose(f.folder, directory: true)
            try await service.store.update { state in
                try state.setProjectEditAccess(project: f.project.id, device: f.peer, target: f.owner,
                    previous: nil, root: root, access: .init(mode: mode, recursive: true), workspace: service.host.directory)
                state.revise()
            }
            library = try await ReviewTestLibrary(root: f.root, store: service.store).library
            let model = try #require(await service.store.snapshot().app.models.first { $0.kind == .mlx && $0.canRun })
            let message = NewMessage(text: question, modelID: model.id, approveCloud: false, cloudPreferenceRevision: nil,
                computerObservation: nil, attachments: nil, toolkitResourceID: nil, toolkitMailAccountID: nil,
                operation: operation, requestID: UUID())
            input = message
            _ = try await ChatProjection.$projectEditEnabled.withValue(true) {
                try await service.message(in: f.chat.id, input: message, deviceID: f.peer)
            }
            try await f.restoreSealedEdit(.files(.modify, names))
            let current = try #require(try await service.store.claimQueuedReply())
            claim = current
            let pin = try #require(await service.store.snapshot().context.requests[current.run.id])
            try #require(pin.editIntent?.paths.sorted() == names.sorted(), "Unrecognized request: \(question)")
            #expect((pin.projectWork != nil) == (checkExit != nil))
        }

        var task: UUID { claim.run.id }
        var file: URL { f.folder.appending(path: "a.md") }

        func run(_ resumed: ClaimedReply? = nil,
                 reply: (@Sendable (ModelRequest) async throws -> String)? = nil,
                 propose: @escaping @Sendable (ModelRequest) async throws -> String) async -> WorkStatus {
            let client = ModelClient(exchange: { _ in throw ModelExecutionError.unavailable },
                exchangeLines: { _, _ in throw ModelExecutionError.unavailable },
                localGenerate: { request, _, _ in
                    let planning = request.context.applicationInstructions.hasPrefix("AIDES-PROJECT-EDITS/1 ")
                    let text: String
                    if planning { text = try await propose(request) }
                    else if let reply { text = try await reply(request) }
                    else { text = "See the recorded project results." }
                    return ModelOutput(text: text, inputTokens: 170, outputTokens: 80)
                })
            let service = f.service
            let gateway = ModelGateway(host: service.host, store: service.store, chatGPT: service.chatGPT,
                                       localModels: library, client: client)
            return await AgentRuntime(resumed ?? claim, gateway: gateway, notifications: ReplyNotifications(),
                                      registry: .init(workspace: service.host.directory), useLoop: true).run()
        }

        // On failure, report only the authorized receipt state, never script output or paths.
        func checkDiagnostic(_ status: WorkStatus) async -> String {
            guard status != .completed else { return "" }
            guard let plan = try? await f.service.operationDetails(task, device: f.owner, summaryOnly: true).plan,
                  let check = plan.steps.first(where: { $0.action == .validate }) else {
                return "No check plan available"
            }
            let phase = plan.steps.map { "\($0.action.rawValue)=\($0.status?.rawValue ?? "absent")" }
                .joined(separator: ", ")
            let request = CommandDisplayRequest(chatID: f.chat.id, operationID: check.id, purpose: .summary)
            guard let row = try? await f.service.commandDisplays(task, request: request, device: f.owner).first else {
                return "\(phase), no check summary available"
            }
            return "\(phase), \(row.outcome.rawValue) after \(row.milliseconds) ms, exit=\(String(describing: row.exitCode))"
        }

        func batches() throws -> [ProjectEditBatch] {
            let result = try ProjectEditJournal.access(directory: f.service.host.directory,
                workspace: claim.owner.workspaceID, create: false) { journal in
                try journal.batches(project: f.project.id).filter { $0.plan.run == task }
            }
            return (result ?? []).sorted { $0.revision < $1.revision }
        }

        func replay() async throws {
            let before = try batches()
            let pin = try ComponentFilePin.choose(file, directory: false)
            _ = try await ChatProjection.$projectEditEnabled.withValue(true) {
                try await f.service.message(in: f.chat.id, input: input, deviceID: f.peer)
            }
            #expect(try await f.service.store.claimQueuedReply() == nil)
            #expect(try batches().map(\.revision) == before.map(\.revision))
            #expect(try ComponentFilePin.choose(file, directory: false) == pin)
        }
    }

    private static func proposal(_ request: ModelRequest, from line: String = "one two three",
                                 edits: [(String, String)], paths: [String] = ["a.md"]) throws -> String {
        let context = request.context
        try #require(context.localOnly && context.attachments.isEmpty)
        let nonce = try #require(context.applicationInstructions.split(separator: "\n").first?.split(separator: " ").last)
        let block = try #require(context.blocks.first { $0.citation == "ProjectTargets" })
        let rows = try JSONDecoder().decode([[String: String]].self, from: Data(block.text.utf8))
        try #require(rows.compactMap { $0["path"] }.sorted() == paths.sorted())
        let refs = try rows.map { row in
            let original = try #require(row["original"])
            try #require(Data(original.utf8) == bytes(line))
            return try #require(row["ref"])
        }
        let steps = edits.map { old, new in
            refs.map { ["ref": $0, "op": "modify", "old": old, "new": new] }
        }
        var body: [String: Any] = ["offer": String(nonce), "edits": try #require(steps.first)]
        if steps.count > 1 { body["then"] = Array(steps.dropFirst()) }
        return String(decoding: try JSONSerialization.data(withJSONObject: body), as: UTF8.self)
    }

    @Test func projectProposalIsNotPermissionForAnOrdinaryLookup() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let turn = try await Turn(f, question: Self.question)
        let claim = turn.claim
        let store = f.service.store
        let state = await store.snapshot()
        let pin = try #require(state.context.requests[turn.task])
        let model = try #require(state.app.models.first { $0.id == pin.modelID })
        try #require(pin.basis?.selectionPolicy == AppState.currentInputPolicy && pin.editIntent != nil)
        #expect(!pin.explicitLookup(local: true))
        let registry = ComponentRegistry(workspace: f.service.host.directory)
        let offer = try await OperationGateway(registry: registry)
            .projectToolOffer(claim: claim, model: model, store: store)
        let base = try ChatContextPreparation.prepare(work: claim.run, model: model, snapshot: state)
        try #require(base.currentMessage.sourceMessageID == claim.origin)
        let plan = try offer.planning(base.currentMessage, pin: pin, model: model, state: state)
        let checked = DispatchPolicy(claim: claim, model: model, plan: plan, registry: registry)
        try checked.validate(state)
        var dependencies = plan.dependencies
        dependencies.projectTool = nil
        let unbound = ContextPlan(purpose: .lookup, input: plan.input, trace: plan.trace, dependencies: dependencies)
        let other = DispatchPolicy(claim: claim, model: model, plan: unbound, registry: registry)
        #expect(throws: ApprovalExpired.self) { try other.validate(state) }
        var legacy = state
        legacy.context.requests[turn.task]?.basis?.selectionPolicy = nil
        #expect(throws: (any Error).self) { try checked.validate(legacy) }
        try await Self.revoke(f)
        let revoked = await store.snapshot()
        #expect(throws: (any Error).self) { try checked.validate(revoked) }
        #expect(revoked.context.calls.isEmpty)
        #expect(try Data(contentsOf: turn.file) == Self.bytes("one two three"))
    }

    @Test func threeChangesToOneLineSurviveReplayAndReverseAsOneFile() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let turn = try await Turn(f, question: Self.question)
        func inode() throws -> UInt64 {
            let attributes = try FileManager.default.attributesOfItem(atPath: turn.file.path)
            return try #require(attributes[.systemFileNumber] as? NSNumber).uint64Value
        }
        let original = try inode()
        let status = await turn.run { try Self.proposal($0, edits: Self.edits) }
        try #require(status == .completed)
        let versions = ["one two three", "1 two three", "1 2 three", "1 2 3"]
        let batches = try turn.batches()
        try #require(batches.count == 3)
        var lastOrder = 0
        for (step, batch) in batches.enumerated() {
            let item = try #require(batch.plan.items.first)
            let receipt = try #require(batch.receipts[item.id])
            #expect(batch.automatic && batch.action == .apply && batch.plan.items.count == 1)
            #expect(item.status == .verified && receipt.status == .verified)
            #expect(receipt.order > lastOrder)
            lastOrder = receipt.order
            let before = try #require(item.before)
            let after = try #require(item.after)
            #expect(Data(before.utf8) == Self.bytes(versions[step]))
            #expect(Data(after.utf8) == Self.bytes(versions[step + 1]))
            if step > 0 {
                let prior = try #require(batches[step - 1].receipts.values.first)
                #expect(batch.targets[item.id]?.pin == prior.pin)
            }
        }
        #expect(try Data(contentsOf: turn.file) == Self.bytes("1 2 3"))
        let final = try inode()
        #expect(original != final)
        try await turn.replay()
        let reopened = try await AidesService(host: f.service.host)
        let result = try await reopened.store.routedEditResult(turn.task, device: f.owner).summary
        try #require(result.files.count == 1 && result.reviews.isEmpty)
        let row = try #require(result.files.first)
        #expect(row.added == 1 && row.removed == 1 && row.canUndo && !row.undone)
        let detail = try await reopened.store.routedEditResult(turn.task, device: f.peer,
            page: (result.revision, row.id, 0)).detail
        let lines = try #require(detail?.rows.map(\.text))
        #expect(lines.contains("one two three") && lines.contains("1 2 3"))
        #expect(!lines.contains("1 two three") && !lines.contains("1 2 three"))
        var revision = result.revision
        for direction: ProjectEditDirection in [.undo, .redo, .undo] {
            let undo = direction == .undo
            let request = ProjectEditReverseRequest(id: UUID(), revision: revision, action: direction, selected: [row.id])
            let device = undo ? f.owner : f.peer
            let response = try await reopened.store.routedEditResult(turn.task, device: device,
                command: .reverse(request)).summary
            let replay = try await reopened.store.routedEditResult(turn.task, device: device,
                command: .reverse(request)).summary
            #expect(response.revision > revision && replay == response)
            revision = response.revision
            #expect(response.files.count == 1 && response.files.first?.undone == undo)
            #expect(try Data(contentsOf: turn.file) == Self.bytes(undo ? "one two three" : "1 2 3"))
            let actual = try inode()
            #expect(actual == (undo ? original : final))
        }
        #expect(try turn.batches().map(\.action) == [.apply, .apply, .apply, .undo, .redo, .undo])
    }

    @Test(arguments: ["netZero", "badLastBaseline"])
    func noPartialWritesDuringPreflight(_ scenario: String) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let turn = try await Turn(f, question: Self.question)
        let original = try ComponentFilePin.choose(turn.file, directory: false)
        let zero = scenario == "netZero"
        let status = await turn.run {
            try Self.proposal($0, edits: [("one", "1"), (zero ? "1" : "missing", "one")])
        }
        #expect(await f.service.store.snapshot().consumedLookups(for: turn.task) == 1)
        if zero { #expect(status == .completed) }
        #expect(try Data(contentsOf: turn.file) == Self.bytes("one two three"))
        #expect(try ComponentFilePin.choose(turn.file, directory: false) == original)
        #expect(try turn.batches().flatMap { $0.receipts.values }.isEmpty)
    }
}

extension ProjectToolMultipleStepsTests {
    @Test(arguments: ["ask", "budget", "revoked"])
    func exactReviewPrecedesAnyWrites(_ scenario: String) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let budget = scenario == "budget"
        let names = budget ? ["a.md", "b.md", "c.md"] : ["a.md"]
        let prompt = budget ? "Edit a.md, b.md and c.md to format the numbers as digits." : Self.question
        let turn = try await Turn(f, question: prompt, names: names, mode: budget ? .direct : .ask)
        // Six consecutive writes to three files exceed the 16-item direct
        // allowance. Their final differences alone would fit without review.
        let edits = budget ? [("one", "ONE"), ("two", "TWO"), ("three", "THREE"),
                              ("ONE", "1"), ("TWO", "2"), ("THREE", "3")] : Self.edits
        if budget { #expect(edits.count * names.count > ProjectEditBudget.directItems) }
        let status = await turn.run { try Self.proposal($0, edits: edits, paths: names) }
        try #require(status == .waiting)
        let store = f.service.store
        let pending = try await store.routedEditResult(turn.task, device: f.owner).summary
        try #require(pending.reviews.count == 1 && pending.files.count == names.count)
        let review = try #require(pending.reviews.first)
        #expect(Set(review.selected) == Set(pending.files.map(\.id)))
        #expect(try turn.batches().flatMap { $0.receipts.values }.isEmpty)
        for row in pending.files {
            let path = f.folder.appending(path: row.name)
            #expect(try Data(contentsOf: path) == Self.bytes("one two three"))
            let page = try await store.routedEditResult(turn.task, device: f.peer,
                page: (pending.revision, row.id, 0)).detail
            let lines = try #require(page?.rows.map(\.text))
            #expect(lines.contains("one two three") && lines.contains("1 2 3"))
            #expect(!lines.contains("1 two three") && !lines.contains("ONE TWO THREE"))
        }
        #expect(await store.snapshot().runs.first?.status == .waiting)
        let request = ProjectEditReviewRequest(revision: pending.revision, id: review.id,
            fingerprint: review.fingerprint, sequence: review.sequence, selected: review.selected)
        if scenario == "revoked" {
            try await Self.revoke(f)
            await #expect(throws: (any Error).self) {
                try await store.routedEditResult(turn.task, device: f.owner, command: .decide(request))
            }
            #expect(try Data(contentsOf: turn.file) == Self.bytes("one two three"))
            #expect(try turn.batches().flatMap { $0.receipts.values }.isEmpty)
            return
        }
        let applied = try await store.routedEditResult(turn.task, device: f.owner, command: .decide(request)).summary
        let duplicate = try await store.routedEditResult(turn.task, device: f.owner, command: .decide(request)).summary
        #expect(duplicate == applied && applied.reviews.isEmpty)
        let next = try #require(try await store.claimQueuedReply())
        #expect(next.run.id == turn.task && next.owner.attemptID != turn.claim.owner.attemptID)
        let resumed = await turn.run(next) { _ in
            Issue.record("Review resumed by generating another proposal")
            throw CancellationError()
        }
        #expect(resumed == .completed)
        #expect(try turn.batches().flatMap { $0.receipts.values }.count == names.count)
        for name in names {
            #expect(try Data(contentsOf: f.folder.appending(path: name)) == Self.bytes("1 2 3"))
        }
        try await turn.replay()
    }

    @Test(arguments: ["queue", "beforeApproval", "afterDispatch"])
    func followUpAtProjectReview(_ scenario: String) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let turn = try await Turn(f, question: Self.question, mode: .ask)
        let store = f.service.store
        let started = await turn.run { try Self.proposal($0, edits: Self.edits) }
        try #require(started == .waiting)
        let pending = try await store.routedEditResult(turn.task, device: f.owner).summary
        let review = try #require(pending.reviews.first)
        let decision = ProjectEditReviewRequest(revision: pending.revision, id: review.id,
            fingerprint: review.fingerprint, sequence: review.sequence, selected: review.selected)
        // Project edits are applied by the approving call itself. Steering
        // afterwards must retain its verified result, without another write.
        if scenario == "afterDispatch" {
            _ = try await store.routedEditResult(turn.task, device:f.owner, command:.decide(decision))
            try #require(try Data(contentsOf:turn.file) == Self.bytes("1 2 3"))
        }
        let note = "改为只读。只向我说明现状，不要再写文件。"
        let queued = scenario == "queue"
        let receipt = try await f.sendFollowUp(to:turn.claim, mode:queued ? .queue : .steer, note, by:f.owner)
        if queued {
            #expect(try await store.claimQueuedReply() == nil)
            let applied = try await store.routedEditResult(turn.task, device:f.owner, command:.decide(decision)).summary
            let retry = try await store.routedEditResult(turn.task, device:f.owner, command:.decide(decision)).summary
            #expect(applied == retry)
        } else if scenario == "beforeApproval" {
            await #expect(throws:(any Error).self) {
                try await store.routedEditResult(turn.task, device:f.owner, command:.decide(decision))
            }
        }
        let applied = scenario != "beforeApproval"
        #expect(try Data(contentsOf:turn.file) == Self.bytes(applied ? "1 2 3" : "one two three"))
        let next = try #require(try await store.claimQueuedReply())
        try #require(next.run.id == turn.task)
        let finished = await turn.run(next, reply:{ request in
            let wire = try request.context.reviewableText()
            #expect(wire.contains(Self.question) && wire.contains(note) == !queued)
            return "Review complete"
        }) { _ in
            Issue.record("A review must not repeat the original proposal")
            throw CancellationError()
        }
        #expect(finished == .completed)
        #expect(try Data(contentsOf:turn.file) == Self.bytes(applied ? "1 2 3" : "one two three"))
        let verified = try turn.batches().flatMap { $0.receipts.values }.filter { $0.status == .verified }
        #expect(verified.count == (applied ? 1 : 0))
        let after = await store.snapshot()
        let updates = after.chatState(for:f.peer).chatFollowUps
        #expect(updates.first { $0.id == receipt.id }?.status == (queued ? .queued : .applied))
        #expect(after.runs.count == (queued ? 2 : 1))
        if let child = receipt.queuedTaskID {
            let successor = try #require(try await store.claimQueuedReply())
            #expect(successor.run.id == child)
            _ = try await f.service.cancelTask(child, deviceID:f.owner)
        }
    }

    @Test func followUpAfterVerifiedProjectWritesDoesNotRepeatThem() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let turn = try await Turn(f, question: Self.question)
        let note = "Please keep the edits. Be read-only from now on. Give a brief summary."
        let completed = await turn.run(reply:{ request in
            #expect(try Data(contentsOf:turn.file) == Self.bytes("1 2 3"))
            if try request.context.reviewableText().contains(note) { return "Summary after update." }
            try await f.sendFollowUp(to:turn.claim, mode:.steer, note, by:f.owner)
            return "Outdated response."
        }) { try Self.proposal($0, edits: Self.edits) }
        #expect(completed == .completed)
        let after = await f.service.store.snapshot()
        #expect(after.runs.count == 1)
        #expect(after.app.chats.first?.messages.last?.text == "Summary after update.")
        #expect(try turn.batches().flatMap { $0.receipts.values }.filter { $0.status == .verified }.count == 3)
        #expect(try Data(contentsOf: turn.file) == Self.bytes("1 2 3"))
        try await turn.replay()
    }

    @Test func lateSteerCannotStrandACompletedCheckOrItsQueue() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let turn = try await Turn(f, question:"Edit a.md to change one to 1. Run the authorized check.sh.", checkExit:0)
        try #require(turn.claim.run.operationSeal != nil)
        let note = "Give a brief summary of what succeeded."
        let later = "Use the final result in a short heading."
        let finalNote = "Also mention whether the check passed."
        let result = await turn.run(reply:{ request in
            let body = try request.context.reviewableText()
            #expect(!body.contains(later))
            if !body.contains(note) {
                try await f.sendFollowUp(to:turn.claim,mode:.steer,note)
                try await f.sendFollowUp(to:turn.claim,mode:.queue,later)
                return "Obsolete draft"
            }
            if !body.contains(finalNote) {
                try await f.sendFollowUp(to:turn.claim,mode:.steer,finalNote)
                return "Another obsolete draft"
            }
            return "Updated one digit and verified the change."
        }) { request in
            try Self.proposal(request,edits:[("one","1")])
        }
        let diagnostic = await turn.checkDiagnostic(result)
        try #require(result == .completed, "\(diagnostic)")
        let final = await f.service.store.snapshot()
        let items = final.chatState(for:f.peer).chatFollowUps
        #expect(items.map(\.text) == [note,later,finalNote])
        #expect(items.map(\.status) == [.applied,.queued,.applied])
        #expect(final.app.chats.first?.messages.first { $0.id == turn.task }?.text == "Updated one digit and verified the change.")
        let commands = try await f.service.operationDetails(turn.task,device:f.owner)
        #expect(commands.entries.filter { $0.action == .validate }.compactMap(\.exitCode) == [0])
        #expect(try turn.batches().flatMap { $0.receipts.values }.count == 1)
        #expect(try Data(contentsOf:turn.file) == Self.bytes("1 two three"))
        let next = try #require(try await f.service.store.claimQueuedReply())
        #expect(next.run.id == items.first { $0.mode == .queue }?.queuedTaskID)
        _ = try await f.service.cancelTask(next.run.id,deviceID:f.owner)
    }

    private static func revoke(_ f: OperationFixture) async throws {
        let grant = try #require(await f.service.store.snapshot().editFolders?[f.project.id])
        _ = try await f.service.setProjectEditFolder(f.project.id, change: .init(
            area: grant.area, target: grant.grantor, previous: grant.binding.revision,
            ticket: nil, access: nil, remove: true), device: f.owner)
    }

    @Test(arguments: ["en", "zh", "passed", "noRepairRequest", "revoked"])
    func aFailedCheckNeverAuthorizesAnotherEditFromTheMessage(_ scenario: String) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let code = scenario == "passed" ? 0 : 1
        let prompt: String = switch scenario {
        case "zh": "修改 a.md，运行已授权的项目检查并纠正失败项。"
        case "noRepairRequest": "Edit a.md to change one to 1. Run the authorized check.sh."
        default: "Edit a.md to change one to 1. Run the authorized check.sh and correct any failures."
        }
        let turn = try await Turn(f, question: prompt, checkExit: code)
        let status = await turn.run { request in
            #expect(!request.context.applicationInstructions.contains("Project check failed"))
            return try Self.proposal(request, edits: [("one", "1")])
        }
        let diagnostic = await turn.checkDiagnostic(status)
        try #require(status == .completed, "\(diagnostic)")
        if scenario == "revoked" { try await Self.revoke(f) }
        let state = await f.service.store.snapshot()
        let operations = try await f.service.operationDetails(turn.task, device: f.owner)
        #expect(operations.entries.filter { $0.action == .validate }.compactMap(\.exitCode) == [Int32(code)])
        #expect(state.consumedLookups(for: turn.task) == 1)
        #expect(try Data(contentsOf: turn.file) == Self.bytes("1 two three"))
        #expect(try turn.batches().flatMap { $0.receipts.values }.count == 1)
        if scenario == "revoked" {
            #expect(state.editFolders?[f.project.id] == nil)
            return
        }
        try await turn.replay()
        let summary = try await f.service.store.routedEditResult(turn.task, device: f.peer).summary
        try #require(summary.files.count == 1)
        #expect(summary.files.first?.added == 1 && summary.files.first?.removed == 1)
        #expect(summary.files.first?.canUndo == true)
    }
}

extension ProjectToolMultipleStepsTests {
    @Test func noDestructiveRepairIsOfferedAfterTheFirstVerifiedEdit() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let turn = try await Turn(f, question: "Edit a.md. Run the project check and fix any failures.", checkExit: 1)
        let status = await turn.run { request in
            guard request.context.applicationInstructions.contains("Project check failed") else {
                return try Self.proposal(request, edits: [("one", "1")])
            }
            let whole = String(decoding: Self.bytes("1 two three").dropFirst(3), as: UTF8.self)
            return try Self.proposal(request, from: "1 two three", edits: [(whole, "replacement")])
        }
        let diagnostic = await turn.checkDiagnostic(status)
        try #require(status == .completed, "\(diagnostic)")
        let store = f.service.store
        let pending = try await store.routedEditResult(turn.task, device: f.owner).summary
        let previous = try #require(pending.files.first { $0.status == .verified })
        #expect(pending.reviews.isEmpty)
        let reread = try await store.routedEditResult(turn.task, device: f.peer).summary
        #expect(reread == pending)
        #expect(try await store.claimQueuedReply() == nil)
        #expect(try Data(contentsOf: turn.file) == Self.bytes("1 two three"))
        try await turn.replay()
        let operations = try await f.service.operationDetails(turn.task, device: f.peer)
        #expect(operations.entries.filter { $0.action == .validate }.compactMap(\.exitCode) == [1])
        #expect(try turn.batches().flatMap { $0.receipts.values }.count == 1)
        #expect(try Data(contentsOf: turn.file) == Self.bytes("1 two three"))
        let final = try await store.routedEditResult(turn.task, device: f.peer).summary
        #expect(final.files.contains { $0.id == previous.id && $0.canUndo })
    }
}
