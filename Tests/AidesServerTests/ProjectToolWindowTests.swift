import AidesCore
@testable import AidesExecution
import Foundation
import Testing
@testable import AidesServer

struct ProjectToolWindowTests {
    @Test func referencesCannotReadOtherFilesOrPatchOutsideTheCurrentFragment() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let content = "\u{feff}" + String(repeating: "漢💡", count: 10_000) + "\r\nold text\r\nlast"
        try Data(content.utf8).write(to: f.folder.appending(path: "daily.md"))
        let tool = try await ProjectEditToolGatewayTests.Tool(f, directive: .files(.modify, ["daily.md"]))
        let offer = try await tool.gateway.projectToolOffer(claim: tool.claim, model: f.model, store: f.service.store)
        let current = await f.service.store.snapshot()
        let intent = try #require(current.context.requests[tool.claim.run.id]?.editIntent)
        let file = try #require(offer.files.first)
        let initial = ProjectToolWindow(width: 256, offsets: [:])
        let nonce = offer.nonce
        for request in [
            #"{"offer":"stale","read":[{"ref":"F1","find":"last"}]}"#,
            #"{"offer":"\#(nonce)","read":[{"ref":"F2","find":"old"}]}"#,
            #"{"offer":"\#(nonce)","read":[{"ref":"F1","offset":"-1"}]}"#,
            #"{"offer":"\#(nonce)","read":[{"ref":"F1","offset":"70020"}]}"#,
            #"{"offer":"\#(nonce)","read":[{"ref":"F1","offset":"7","path":"other.md"}]}"#,
            #"{"offer":"\#(nonce)","read":[{"ref":"F1","offset":"7"}],"edits":[]}"#
        ] {
            #expect(throws: ProjectToolProposal.Invalid.self) { try initial.request(request, offer: offer) }
        }
        let read = #"{"offer":"\#(nonce)","read":[{"ref":"F1","offset":"69999"}]}"#
        let offsets = try #require(try initial.request(read, offer: offer))
        let tail = ProjectToolWindow(width: 256, offsets: offsets)
        // A return to the first window after new evidence is legitimate.
        // Cycling to the same bytes without further progress is not.
        var progress = ProjectToolWindow.Progress()
        try progress.observe(initial, offer: offer, sequence: 0)
        try progress.observe(tail, offer: offer, sequence: 0)
        try progress.observe(initial, offer: offer, sequence: 0)
        #expect(throws: ProjectToolProposal.Invalid.self) {
            try progress.observe(tail, offer: offer, sequence: 0)
        }
        try progress.observe(tail, offer: offer, sequence: 1)
        for window in [initial, tail] {
            let excerpt = try #require(try window.excerpt(file))
            #expect(Data(content.utf8)[excerpt.range] == Data(excerpt.text.utf8))
        }
        let proposal = #"{"offer":"\#(nonce)","edits":[{"ref":"F1","op":"modify","old":"old text\nlast","new":"new text\nlast"}]}"#
        func commands(_ window: ProjectToolWindow) throws -> [ProjectToolEdit] {
            try offer.commands(from: proposal, run: tool.claim.run.id, intent: intent, grant: tool.grant,
                               limitedTo: nil, window: window)
        }
        #expect(throws: ProjectToolProposal.Invalid.self) { try commands(initial) }
        let candidate = try #require(try commands(tail).first?.input.text)
        let expected = content.replacingOccurrences(of: "old text", with: "new text")
        #expect(candidate.utf8.elementsEqual(expected.utf8))
        let duplicate = ProjectToolProposal(reference: "F1", kind: .modify, destination: nil, old: "漢💡", new: "ok")
        #expect(throws: ProjectToolProposal.Invalid.self) {
            try duplicate.candidate(original: content, visible: 3..<10)
        }
    }
}

extension ProjectToolWindowTests {
    /// Synthetic local model and paired relay. The resource helper, journal,
    /// version checks, decision routing and recovery operate on real files.
    @Test(.timeLimit(.minutes(2)), arguments: [false, true])
    func largeTurnRequiresLocalFragmentsAndSeparateReview(remote: Bool) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let store = f.service.store
        let library = try await ReviewTestLibrary(root: f.root, store: store).library
        let model = try #require(await store.snapshot().app.models.first { $0.kind == .mlx && $0.canRun })
        let other = f.root.appending(path: "other/Project")
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        let path = (remote ? other : f.folder).appending(path: "daily.md")
        let counterpart = (remote ? f.folder : other).appending(path: "daily.md")
        let padding = String(repeating: "notes ", count: 12000)
        let before = "First line\r\n" + padding + "Section Delta: old heading"
        let after = before.replacingOccurrences(of: "old heading", with: "new heading")
        try Data(before.utf8).write(to: path)
        try Data("untouched".utf8).write(to: counterpart)
        let prompt = "Edit daily.md to update the heading in Section Delta."
        let claim: ClaimedReply
        let pump: Task<Int, Error>?
        if remote {
            let session = try await RemoteProjectEditRunTests.Session(f, mode: .direct, prompt: prompt, modelID: model.id)
            let target = try await RemoteProjectEditRelayRunTests.Device(f, session, folder: other)
            claim = session.claim
            pump = Task { try await target.listen() }
        } else {
            try await f.registerResourceHost()
            try await store.update { state in
                try state.setProjectEditAccess(project: f.project.id, device: f.peer, target: f.owner,
                    previous: nil, root: .choose(f.folder, directory: true), access: .init(mode: .direct, recursive: false),
                    workspace: f.service.host.directory)
                state.revise()
            }
            let input = NewMessage(text: prompt, modelID: model.id, approveCloud: false, cloudPreferenceRevision: nil,
                                   computerObservation: nil, attachments: nil, toolkitResourceID: nil,
                                   toolkitMailAccountID: nil, requestID: UUID())
            _ = try await ChatProjection.$projectEditEnabled.withValue(true) {
                try await f.service.message(in: f.chat.id, input: input, deviceID: f.peer)
            }
            try await f.restoreSealedEdit(.files(.modify, ["daily.md"]))
            claim = try #require(try await store.claimQueuedReply())
            pump = nil
        }
        do {
            let client = ModelClient(exchange: { _ in throw ModelExecutionError.unavailable },
                exchangeLines: { _, _ in throw ModelExecutionError.unavailable }, localGenerate: { request, _, _ in
                    let context = request.context
                    try #require(context.localOnly && context.applicationInstructions.hasPrefix("AIDES-PROJECT-EDITS/1 "))
                    #expect(try context.inputBytes() < 12000)
                    let nonce = try #require(context.applicationInstructions.split(separator: "\n").first?.split(separator: " ").last)
                    let data = try #require(context.blocks.first { $0.citation == "ProjectTargets" })
                    let rows = try JSONDecoder().decode([[String:String]].self, from: Data(data.text.utf8))
                    let ref = try #require(rows.first)
                    #expect(ref["original"] == nil && ref["bytes"] == String(before.utf8.count))
                    let excerpt = try #require(ref["excerpt"])
                    let response: String
                    if excerpt.contains("First line") {
                        #expect(!excerpt.contains("old heading"))
                        response = #"{"offer":"\#(nonce)","read":[{"ref":"F1","find":"Section Delta"}]}"#
                    } else {
                        #expect(excerpt.hasSuffix("old heading"))
                        response = #"{"offer":"\#(nonce)","edits":[{"ref":"F1","op":"modify","old":"old heading","new":"new heading"}]}"#
                    }
                    return ModelOutput(text: response, inputTokens: 120, outputTokens: 35)
                })
            let gateway = ModelGateway(host: f.service.host, store: store, chatGPT: f.service.chatGPT,
                                       localModels: library, client: client)
            let result = await AgentRuntime(claim, gateway: gateway, notifications: ReplyNotifications(),
                                            registry: .init(workspace: f.service.host.directory), useLoop: true).run()
            let current = await store.snapshot()
            let run = claim.run.id
            try #require(result == .waiting && current.runs.last?.error == "projectEditApproval",
                         "\(current.runs.last?.error ?? "nil")")
            #expect(current.consumedLookups(for: run) == 2)
            #expect(try Data(contentsOf: path) == Data(before.utf8))
            let pending = try await store.routedEditResult(run, device: f.peer).summary
            #expect(!String(decoding: try AppJSON.encoder().encode(pending), as: UTF8.self).contains("heading"))
            let item = try #require(pending.files.first)
            var cursor: Int? = 0
            var deleted = "", inserted = ""
            var pages = 0
            while let offset = cursor {
                let response = try await store.routedEditResult(run, device: f.owner,
                                                                 page: (pending.revision, item.id, offset))
                let page = try #require(response.detail)
                #expect(try AppJSON.encoder().encode(page).count < 2_000_000)
                for row in page.rows {
                    let text = row.text + (row.ending == "CRLF" ? "\r\n" : "")
                    if row.old != nil { deleted += text }
                    if row.new != nil { inserted += text }
                }
                cursor = page.next
                pages += 1
                try #require(pages < 10)
            }
            #expect(pages >= 3)
            #expect(deleted.utf8.elementsEqual(before.utf8))
            #expect(inserted.utf8.elementsEqual(after.utf8))
            func approve(_ pending: ProjectEditResults, device: UUID) async throws -> ProjectEditResults {
                let review = try #require(pending.reviews.first)
                let decision = ProjectEditReviewRequest(revision: pending.revision, id: review.id,
                    fingerprint: review.fingerprint, sequence: review.sequence, selected: review.selected)
                #expect(try AppJSON.encoder().encode(decision).count < 1024)
                return try await store.routedEditResult(run, device: device, command: .decide(decision)).summary
            }
            let applied = try await approve(pending, device: f.owner)
            try #require(applied.files.first?.canUndo == true)
            #expect(try Data(contentsOf: path) == Data(after.utf8))
            let undo = ProjectEditReverseRequest(id: UUID(), revision: applied.revision, action: .undo,
                                                 selected: [item.id])
            let reversing = try await store.routedEditResult(run, device: f.peer, command: .reverse(undo)).summary
            let restored = try await approve(reversing, device: f.peer)
            #expect(restored.files.first?.canRedo == true)
            #expect(try Data(contentsOf: path) == Data(before.utf8))
            #expect(try Data(contentsOf: counterpart) == Data("untouched".utf8))
        } catch {
            pump?.cancel()
            _ = try await pump?.value
            throw error
        }
        if let pump {
            pump.cancel()
            #expect(try await pump.value == 2)
        }
    }
}

extension ProjectToolWindowTests {
    @Test(arguments: [ProjectEditPlanningIssue.size, .encoding])
    func invalidSourceIsRejectedBeforeDispatchAndOnlyFixedHintsAreShared(_ issue: ProjectEditPlanningIssue) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let path = f.folder.appending(path: "daily.md")
        let bytes = issue == .size ? Data(repeating: 65, count: ProjectEditBudget.hardFileBytes + 1) : Data([0xff])
        try bytes.write(to: path)
        let tool = try await ProjectEditToolGatewayTests.Tool(f, directive: .files(.modify, ["daily.md"]))
        let gateway = ModelGateway(host: f.service.host, store: f.service.store, chatGPT: f.service.chatGPT,
                                   localModels: f.service.localModels, client: ModelClient())
        let result = await AgentRuntime(tool.claim, gateway: gateway, notifications: ReplyNotifications(),
                                        registry: .init(workspace: f.service.host.directory), useLoop: true).run()
        let state = await f.service.store.snapshot()
        var run = try #require(state.runs.first { $0.id == tool.claim.run.id })
        #expect(result == .waiting && state.consumedLookups(for: run.id) == 0)
        #expect(run.summary().projectEditPlanningIssue == issue)
        #expect(try Data(contentsOf: path) == bytes)
        let event = TaskProgress(workspaceID: UUID(), taskID: run.id, chatID: run.chatID,
            originMessageID: run.inputMessageID, attemptID: UUID(), sequence: 1, status: .waiting, phase: .waiting,
            verified: 0, missing: 0, date: .now)
        #expect(run.summary().projected(for: event)?.projectEditPlanningIssue == issue)
        run.error = issue.rawValue + " /private/path"
        #expect(run.summary().projectEditPlanningIssue == nil)
        #expect(!String(decoding: try AppJSON.encoder().encode(run.summary()), as: UTF8.self).contains("/private/path"))
    }
}
