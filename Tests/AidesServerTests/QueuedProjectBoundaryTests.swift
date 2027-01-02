#if DEBUG
import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Foundation
import Synchronization
import Testing
import struct Vapor.Abort

/// Only the provider output is synthetic. Use the normal store, paired clients,
/// approvals and local check in OperationFixture's disposable project.
struct QueuedProjectBoundaryTests {
    private let filename = "handover.md"
    private let answer = "PK27\nCheck passed. Report created and verified."

    private func run(_ claim: ClaimedReply, on service: AidesService,
                     expecting status: WorkStatus, reply: String = "Fixture.") async throws -> [ModelContext] {
        let gateway = ModelGateway(host: service.host, store: service.store, chatGPT: service.chatGPT,
                                   localModels: service.localModels, client: ModelClient())
        let runtime = AgentRuntime(claim, gateway: gateway, notifications: ReplyNotifications(),
            registry: .init(workspace: service.host.directory), useLoop: true)
        let seen = Mutex<[ModelContext]>([])
        let result = await ModelClient.$stubReceiver.withValue({ request in
            seen.withLock { $0.append(request.context) }
            return ModelOutput(text: request.requiresCompleteOutput ? #"{"action":"answer"}"# : reply,
                               inputTokens: nil, outputTokens: nil)
        }) { await runtime.run() }
        if result != status {
            let state = await service.store.snapshot()
            let owner = try #require(state.context.requests[claim.run.id]?.deviceID)
            let details = try await service.operationDetails(claim.run.id, device: owner)
            print("check stages: \(details.entries.map { ($0.action, $0.status) })")
        }
        try #require(result == status)
        return seen.withLock { $0 }
    }

    // The unqualified route uses explicitReview=false even though the service
    // method defaults to true. Exercise both projections on each device.
    private func views(_ service: AidesService, task: UUID, device: UUID,
                       owner: UUID, pending: Bool) async throws -> OperationDetails {
        let compact = try await service.operationDetails(task, device: device, summaryOnly: true, explicitReview: false)
        let normal = try await service.operationDetails(task, device: device, explicitReview: false)
        let review = try await service.operationDetails(task, device: device, explicitReview: true)
        let plan = try #require(compact.plan)
        #expect(plan == normal.plan && plan == review.plan)
        #expect(plan.taskID == task && plan.steps.map(\.action) == [.inspect, .validate, .createReport, .verifyReport])
        #expect(plan.steps.first { $0.action == .validate }?.exitCode == 0)
        #expect(compact.entries.isEmpty && review.originDevice == owner)
        let targets = review.entries.filter { $0.action == .createReport || $0.action == .verifyReport }
        #expect(targets.count == (pending ? 1 : 2) && targets.allSatisfy { $0.target == filename })
        #expect(review.entries.count == (pending ? 3 : 4))
        #expect(normal.entries.count == (device == owner ? review.entries.count : 0))
        let bodies = review.entries.compactMap(\.changes)
        #expect(bodies.count == (pending ? 1 : 0))
        #expect(normal.entries.compactMap(\.changes).count == (pending && device == owner ? 1 : 0))
        if pending {
            #expect(plan.status == .waiting && review.entries.last?.status == .pending)
        } else {
            #expect(plan.status == .completed && plan.steps.allSatisfy { $0.status == .verified })
        }
        print("queueViews origin=\(device == owner) pending=\(pending) steps=\(plan.steps.count) default=\(normal.entries.count) review=\(review.entries.count) bodies=\(bodies.count)")
        return review
    }

    // A started queue item remains linked through the host receipt. The
    // projected answer belongs to the transcript. It grants no replay right.
    private func projection(_ state: ServerState, device: UUID, receipt: ChatFollowUp,
                            phase: String) throws {
        let app = state.chatState(for: device)
        let child = try #require(receipt.queuedTaskID)
        let links = app.chatFollowUps.filter { $0.queuedTaskID == child }
        try #require(links.count == 1)
        let link = links[0]
        #expect(link.taskID == receipt.taskID && link.chatID == receipt.chatID && link.id == receipt.id)
        let parent = try #require(app.tasks.first { $0.id == link.taskID })
        let successor = try #require(app.tasks.first { $0.id == child })
        #expect(parent.chatID == link.chatID && parent.inputMessageID == link.originMessageID)
        #expect(parent.status == .completed && parent.hasOperations == true)
        #expect(successor.chatID == link.chatID && successor.inputMessageID == link.id)
        #expect(link.status == (successor.status == .queued ? .queued : .started))
        let chat = try #require(app.chats.first { $0.id == link.chatID })
        let visible = chat.messages.contains { $0.id == parent.id && $0.role == .assistant && $0.text == answer }
        let canReuse = [link.originMessageID, parent.id].filter { MemoryWorkspaceAdapter.canReference($0, in: state) }
        #expect(visible && canReuse.isEmpty)
        #expect([link.originMessageID, parent.id].allSatisfy {
            MemoryWorkspaceAdapter.canReference($0, currentChat: link.chatID, device: device, in: state)
        })
        print("queueProjection phase=\(phase) origin=\(state.context.requests[parent.id]?.deviceID == device) links=\(links.count) visible=\(visible) reusable=\(canReuse.count)")
    }

    // Both device routing and work receipts are .progress. Accept exactly the
    // authenticated facts for THIS request. An unrecognized block is not
    // evidence of either a leak or absence and must fail this fixture.
    private func checkInput(_ input: ModelContext, question: String, pin: ContextRequest,
                            state: ServerState, trace: ContextTrace, observation: String) throws {
        let current = input.currentMessage
        #expect(current.role == .user && current.sourceMessageID == pin.origin && current.text == question)
        #expect(input.excerpts.isEmpty && input.userUpdates.isEmpty)
        if let parent = pin.queuedAfter {
            let run = try #require(state.runs.first { $0.id == parent })
            let room = try #require(state.app.chats.first { $0.id == run.chatID })
            let first = try #require(room.messages.first { $0.id == run.inputMessageID })
            #expect(input.history.compactMap(\.sourceMessageID) == [first.id, parent])
            #expect(input.history.map(\.text) == [first.text, answer])
            #expect(input.history.map(\.role) == [.user, .assistant])
        } else {
            #expect(input.history.isEmpty && pin.basis?.recall == .selectedOnly)
        }
        #expect(try input.currentUserText() == question)
        let device = try #require(pin.deviceTurn)
        let available = device.hasFileAccess(in: state, scope: pin.scope)
        let facts = ContextBlock(.progress, citation: DeviceTurn.citation, label: "Device scope",
                                 text: device.modelFacts(available: available))
        let progress = input.blocks.filter { $0.kind == .progress }
        let routing = progress.filter { $0 == facts }.count
        let execution = progress.filter { $0.text == observation }.count
        let unknown = progress.count - routing - execution
        let references = input.blocks.filter { $0.kind == .reference }
        let sources = trace.sources.filter { $0.kind == .reference }
        print("queueMaterial device=\(routing) parentExecution=\(execution) unknownProgress=\(unknown) referenceBlocks=\(references.count) referenceSources=\(sources.count) semanticUse=unknown")
        #expect(routing == 1 && execution == 0 && unknown == 0)
        #expect(references.isEmpty && sources.isEmpty)
        #expect(input.blocks.count == routing && trace.sources.isEmpty)
        let text = try input.reviewableText()
        #expect(!text.contains(observation))
        #expect(text.contains(answer) == (pin.queuedAfter != nil))
        #expect(text.contains("PK27") == (pin.queuedAfter != nil))
        #expect(!["BD42", "LM86"].contains { text.contains($0) })
    }

    @Test(arguments: [false, true])
    func reportReceiptDoesNotGrantQueuedRead(_ fromPeer: Bool) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let sender = fromPeer ? f.peer : f.owner
        let store = f.service.store
        let binding = try #require(await store.snapshot().chatState.projects.first?.checkBinding)
        let intent = ProjectIntent(binding: binding.id, policy: nil, runCheck: true, report: filename)
        let input = NewMessage(text: "Run check.sh and create handover.md. Reply in two lines. First give the release label PK27, then state whether the check passed and the report was created and verified.",
            modelID: f.model.id, approveCloud: false, cloudPreferenceRevision: nil, computerObservation: nil,
            attachments: nil, toolkitResourceID: nil, toolkitMailAccountID: nil, operation: intent)
        _ = try await f.service.message(in: f.chat.id, input: input, deviceID: f.owner)
        let parent = try #require(try await store.claimQueuedReply())
        let task = parent.run.id
        _ = try await run(parent, on: f.service, expecting: .waiting)
        let queued = try await f.sendFollowUp(to: parent, mode: .queue, "请在原任务交付后再核对摘要。", by: sender)
        // Queueing a separate question preserves the original approval.
        // Superseding it with a .steer is covered by ProjectLabelDispatchTests.
        func approve(_ action: ProjectAction) async throws -> OperationDecision {
            let page = try await f.service.operationDetails(task, device: f.peer)
            let step = try #require(page.entries.last)
            try #require(step.status == .pending && step.action == action)
            let decision = OperationDecision(id: step.id, fingerprint: step.fingerprint,
                sequence: try #require(page.sequence), approve: true)
            _ = try await f.service.decide(task, input: decision, device: f.peer)
            return decision
        }
        _ = try await approve(.validate)
        let check = try #require(try await store.claimQueuedReply())
        try #require(check.run.id == task)
        _ = try await run(check, on: f.service, expecting: .waiting)
        let pending = try await views(f.service, task: task, device: f.owner, owner: f.owner, pending: true)
        let paired = try await views(f.service, task: task, device: f.peer, owner: f.owner, pending: true)
        let preview = try #require(pending.entries.last?.changes)
        #expect(paired.entries.last?.changes == preview)
        let approved = try await approve(.createReport)
        let final = try #require(try await store.claimQueuedReply())
        try #require(final.run.id == task)
        let main = try await run(final, on: f.service, expecting: .completed, reply: answer)
        let sent = try #require(main.last)
        #expect(sent.userUpdates.isEmpty)
        #expect(sent.blocks.contains { $0.kind == .progress && $0.text.contains(filename) })
        let target = f.folder.appending(path: filename)
        let report = try Data(contentsOf: target)
        #expect(report.elementsEqual(preview.utf8))
        let state = await store.snapshot()
        let request = try #require(state.context.requests[task])
        let plan = try #require(request.projectWork)
        let grant = try Policy().current(request, in: state)
        let book = try await store.inspect { live, tx in
            try TaskLedger(tx).operations(final.run, in: live)
        }
        let observation = try book.observation(for: plan, updates: request.steering)
        #expect(sent.blocks.filter { $0.kind == .progress && $0.text == observation }.count == 1)
        let write = try #require(book.entries.first { $0.operation.action == .createReport })
        let verify = try #require(book.entries.first { $0.operation.action == .verifyReport })
        #expect(write.operation.id == approved.id && write.fingerprint == approved.fingerprint)
        #expect(write.status == .verified && verify.status == .verified)
        #expect(write.artifact != nil && write.artifact == verify.artifact)
        #expect(write.payloadDigest == verify.payloadDigest && write.payloadDigest == LocalImport.digest(report))
        let canonical = try OperationGateway.report(plan: plan, book: book, script: grant.digest)
        #expect(canonical == report)
        for device in [f.owner, f.peer] {
            try projection(state, device: device, receipt: queued, phase: "committed")
        }

        // Reopen the same persisted workspace between delivery and queue claim.
        let service = try await AidesService(host: f.service.host)
        let child = try #require(try await service.store.claimQueuedReply())
        try #require(child.run.id == queued.queuedTaskID && child.origin == queued.id)
        let ready = await service.store.snapshot()
        let pin = try #require(ready.context.requests[child.run.id])
        #expect(pin.deviceID == sender && pin.queuedAfter == task && pin.queueHistoryRevision != nil)
        #expect(pin.projectWork == nil && child.run.operationSeal == nil && pin.selection == nil)
        #expect(pin.basis?.attachmentDigest == nil && ready.pendingChatAttachments?[child.run.id] == nil)
        let chat = try #require(ready.app.chats.first { $0.id == f.chat.id })
        let before = try #require(chat.messages.firstIndex { $0.id == child.origin })
        let history = ChatHistory(ready, chat: chat, before: before, work: child.run, local: true)
        #expect(!history.previousUnavailable && history.earlier.isEmpty)
        #expect(history.recent.map(\.id) == [parent.origin, task])
        #expect(history.recent.map(\.text) == [input.text, answer])
        let requests = try await run(child, on: service, expecting: .completed)
        let after = await service.store.snapshot()
        let trace = try #require(after.context.traces[child.run.id])
        try #require(!requests.isEmpty && trace.calls == requests.count)
        #expect(trace.sources.isEmpty && trace.attachmentLabels?.isEmpty != false)
        for request in requests {
            try checkInput(request, question: queued.text, pin: pin, state: ready, trace: trace, observation: observation)
            #expect(request.attachments.isEmpty)
            let text = try request.reviewableText()
            #expect(text.contains(filename))
            #expect(!request.blocks.contains { $0.text.contains(filename) })
            #expect(![approved.id.uuidString, write.payloadDigest, write.fingerprint].contains { text.contains($0) })
            #expect(!text.contains(String(decoding: report, as: UTF8.self)))
        }
        print("queueDispatch fromPeer=\(fromPeer) calls=\(requests.count) gap=\(history.previousUnavailable) sources=\(trace.sources.count) attachments=\(trace.attachmentLabels?.count ?? 0)")
        for device in [f.owner, f.peer] {
            try projection(after, device: device, receipt: queued, phase: "reopened")
            // Exercise the exact inputs used by the desktop progress row and
            // citation disclosure. No text search is needed to find the parent.
            let boot = try await ChatProjection.$enabled.withValue(true) {
                try await ChatProjection.$turnEnabled.withValue(true) {
                    try await service.bootstrap(deviceID: device)
                }
            }
            let link = try #require(boot.state.chatFollowUps.first { $0.queuedTaskID == child.run.id })
            let thread = try #require(boot.state.chats.first { $0.id == link.chatID })
            let origin = thread.messages.filter { $0.id == link.originMessageID && $0.role == .user }
            let answerRow = try #require(thread.messages.first { $0.id == link.taskID && $0.role == .assistant })
            #expect(origin.count == 1 && boot.archivedProgress?[link.taskID] == link.originMessageID)
            if ChatProjection.available {
                #expect(answerRow.turnIdentity?.taskID == link.taskID)
                #expect(answerRow.turnIdentity?.originMessageID == link.originMessageID)
            }
            let gateway = OperationGateway(registry: ComponentRegistry(workspace: service.host.directory))
            let publicTrace = try gateway.trace(child.run.id, device: device, in: after)
            let panel = after.citationTrace(publicTrace, task: child.run.id, device: device)
            let gap = panel.trace.omissions.contains("The previous exchange was withheld. Select its sources again or restate the details.")
            #expect(!gap && panel.trace.sources.isEmpty)
            print("queuePanel origin=\(device == f.owner) anchors=\(origin.count) gap=\(gap) sources=\(panel.trace.sources.count)")
            let page = try await views(service, task: task, device: device, owner: f.owner, pending: false)
            #expect(page.plan?.originMessageID == parent.origin && page.plan?.chatID == f.chat.id)
            #expect(page.entries.contains { $0.id == approved.id && $0.payloadBytes == report.count })
        }
        try await resubmit(report, on: service, chat: f.chat.id, model: f.model.id, device: sender, observation: observation)
        try await revoke(f, service: service, binding: binding.id, receipt: queued, old: approved, target: target)
    }

    // A new explicit message can supply the approved bytes. This tests exact
    // input equality only, never provenance of a file on the sender's device.
    private func resubmit(_ data: Data, on service: AidesService, chat: UUID,
                          model: UUID, device: UUID, observation: String) async throws {
        var selection = TurnSelection(revision: await service.store.snapshot().contextRevision ?? 0)
        selection.modelID = model
        selection.selectedOnly = true
        let file = ChatFileAttachment(name: filename, text: String(decoding: data, as: UTF8.self))
        let input = NewMessage(text: "Compare this claim with the attachment. The check passed.",
            modelID: model, approveCloud: false, cloudPreferenceRevision: nil, computerObservation: nil,
            attachments: [file], toolkitResourceID: nil, toolkitMailAccountID: nil,
            selection: selection, requestID: UUID())
        _ = try await service.message(in: chat, input: input, deviceID: device)
        let claim = try #require(try await service.store.claimQueuedReply())
        let ready = await service.store.snapshot()
        let pin = try #require(ready.context.requests[claim.run.id])
        let pending = try #require(ready.pendingChatAttachments?[claim.run.id])
        let digest = try TaskBasis.fingerprint(pending)
        #expect(pin.queuedAfter == nil && pin.projectWork == nil && claim.run.operationSeal == nil)
        #expect(pin.basis?.recall == .selectedOnly && pin.basis?.attachmentDigest == digest)
        #expect(pending.deviceID == device && pending.files.map(\.id) == [file.id])
        let actual = try await run(claim, on: service, expecting: .completed)
        try #require(actual.count == 1)
        let sent = actual[0]
        let exact = sent.attachments.filter { $0.text?.utf8.elementsEqual(data) == true }
        #expect(sent.attachments.count == 1 && exact.count == 1)
        #expect(sent.attachments.first?.id == file.id)
        let trace = try #require(await service.store.snapshot().context.traces[claim.run.id])
        try checkInput(sent, question: input.text, pin: pin, state: ready, trace: trace, observation: observation)
        print("queueResupply calls=\(actual.count) exactPayloads=\(exact.count) originalFileIdentity=unknown")
    }

    private func revoke(_ f: OperationFixture, service: AidesService, binding: UUID,
                        receipt: ChatFollowUp, old: OperationDecision, target: URL) async throws {
        // Move only the synthetic output. Historical receipts attest to the
        // observed operation, not to this file still existing at its old name.
        let task = receipt.taskID
        try FileManager.default.moveItem(at: target, to: f.root.appending(path: "moved.md"))
        let page = try await service.operationDetails(task, device: f.peer, explicitReview: true)
        #expect(page.entries.count == 4 && page.entries.last?.status == .verified)
        #expect(page.entries.allSatisfy { $0.changes == nil })
        _ = try await service.setFolder(f.project.id, change: .init(remove: binding), device: f.owner)
        for phase in ["revoked", "rebound"] {
            if phase == "rebound" {
                let choice = ProjectFolderChoice(project: f.project.id, area: try #require(f.project.areaID),
                    device: f.owner, folder: f.folder, platform: .trustedMac, canReport: true, previous: nil)
                let ticket = try choice.stage(in: service.host.directory)
                _ = try await service.setFolder(f.project.id, change: .init(ticket: ticket), device: f.owner)
            }
            let snapshot = await service.store.snapshot()
            var denied = 0
            for device in [f.owner, f.peer] {
                try projection(snapshot, device: device, receipt: receipt, phase: phase)
                for (compact, review) in [(true, false), (false, false), (false, true)] {
                    do {
                        _ = try await service.operationDetails(task, device: device, summaryOnly: compact, explicitReview: review)
                    } catch let error as Abort where error.status == .forbidden {
                        denied += 1
                    }
                }
            }
            #expect(denied == 6)
            print("queueAccess phase=\(phase) denied=\(denied)")
        }
        do {
            _ = try await service.decide(task, input: old, device: f.peer)
            Issue.record("A completed report accepted an obsolete approval")
        } catch let error as Abort {
            #expect(error.status == .conflict)
        }
        #expect(try await service.store.claimQueuedReply() == nil)
        #expect(!FileManager.default.fileExists(atPath: target.path))
    }
}
#endif
