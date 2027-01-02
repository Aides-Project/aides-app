#if DEBUG
import AidesCore
import AidesExecution
import Foundation
import Synchronization
import Testing
@testable import AidesServer

struct WorkingDocumentTests {
    private func run(_ f: OperationFixture, service: AidesService, text: String,
                     script: [String], observe: (@Sendable (Int, ServerState) throws -> Void)? = nil,
                     dynamic: (@Sendable (Int, ModelContext) -> String)? = nil) async throws -> (UUID, [ModelContext]) {
        let message = NewMessage(text: text, modelID: f.model.id, approveCloud: false,
            cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil,
            toolkitResourceID: nil, toolkitMailAccountID: nil)
        _ = try await service.message(in: f.chat.id, input: message, deviceID: f.peer)
        let claim = try #require(try await service.store.claimQueuedReply())
        let gateway = ModelGateway(host: service.host, store: service.store, chatGPT: service.chatGPT,
                                   localModels: service.localModels, client: ModelClient())
        let runtime = AgentRuntime(claim, gateway: gateway, notifications: ReplyNotifications(),
            registry: ComponentRegistry(workspace: service.host.directory), useLoop: true)
        let sent = Mutex<[ModelContext]>([])
        let status = await ModelClient.$stubReceiver.withValue({ request in
            let index = sent.withLock { frames in frames.append(request.context); return frames.count - 1 }
            if let observe { try observe(index, await service.store.snapshot()) }
            let token = request.context.applicationInstructions.components(separatedBy: #""version":""#).last!.prefix(12)
            let step = dynamic?(index, request.context) ?? (script.indices.contains(index) ? script[index] : #"{"action":"answer"}"#)
            let output = step.replacingOccurrences(of: "$V", with: String(token))
            return ModelOutput(text: output, inputTokens: 30, outputTokens: 10)
        }) { await runtime.run() }
        let frames = sent.withLock { $0 }
        try #require(status == .completed)
        if dynamic == nil { try #require(frames.count == script.count) }
        return (claim.run.id, frames)
    }

    private let read = #"{"context":{"version":"$V","read":"t8","offset":0}}"#
    private let compress = #"{"context":{"version":"$V","compress":"t8","summary":"Pier 17"}}"#
    private let answer = #"{"action":"answer"}"#

    private func seed(_ f: OperationFixture) async throws -> UUID {
        let chat = ContinuityConversation(fixture: f)
        for i in 1...7 {
            try await chat.reply("Independent record \(i)", answer: String(repeating: "Timber in store. ", count: 298))
        }
        let last = try await chat.reply("Where is the new meeting point?", answer: "By the old lighthouse near Pier 17.")
        return last.claim.origin
    }


    @Test(arguments: [0, 1, 2])
    func retiredSettingsKeepTextAndOnlyStillValidSummaries(oldVersion: Int) async throws {
        let invalidated = oldVersion != 1
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let source = try await seed(f)
        let (task, _) = try await run(f, service: f.service, text: "Shorten this entry.",
                                       script: [read, compress, answer, "Noted."])
        let state = await f.service.store.snapshot()
        let owner = try #require(state.context.requests[task])
        let edit = try #require(owner.documentChanges?.last)
        let rows = try #require(state.app.chats.first { $0.id == f.chat.id }?.messages)
        let first = rows[0].id
        let sourceReply = try #require(rows.first { $0.id == edit.source.reply })
        let question = try #require(rows.first { $0.id == source })
        let digest = LocalImport.digest(Data(question.text.utf8))
        let stamp = DocumentFrame.digest("1/\(digest)/" + sourceReply.text)
        let oldSource = WorkingDocument.Source(user: source, reply: sourceReply.id, revision: edit.source.revision, stamp: stamp)
        let seal = WorkingDocument.seal(oldSource, call: edit.call, origin: owner.origin, text: "Pier 17")
        let legacy = [first: 0, source: oldVersion]
        let encoded = try AppJSON.encoder().encode(legacy)
        try await f.service.store.auxiliary { _, tx in
            typealias Object = [String: Any]
            let payload = try #require(try tx.rows("SELECT payload FROM state WHERE id=1").first)
            var header = try #require(JSONSerialization.jsonObject(with: payload) as? Object)
            header["contextVisibility"] = try JSONSerialization.jsonObject(with: encoded)
            try tx.write("UPDATE state SET payload=? WHERE id=1", [.blob(try JSONSerialization.data(withJSONObject: header))])
            for key in ["request:" + task.uuidString, "call:" + edit.call.uuidString] {
                let raw = try #require(try tx.rows("SELECT payload FROM context_v1 WHERE key=?", [.text(key)]).first)
                let text = String(decoding: raw, as: UTF8.self)
                    .replacingOccurrences(of: edit.source.stamp, with: stamp)
                    .replacingOccurrences(of: edit.seal, with: seal)
                try tx.write("UPDATE context_v1 SET payload=? WHERE key=?", [.blob(Data(text.utf8)), .text(key)])
            }
        }
        let reopened = try await AidesService(host: f.service.host)
        let snapshot = await reopened.store.snapshot()
        let shown = try snapshot.currentChatDocument(chatID: f.chat.id, device: f.peer)
        #expect(shown.entries.first?.text == rows[0].text)
        #expect(shown.entries.contains { $0.role == nil && $0.text == "Pier 17" } == !invalidated)
        #expect(shown.entries.contains { $0.text == sourceReply.text } == invalidated)
        let (next, _) = try await run(f, service: reopened, text: "Add a question.", script: [answer, "Added."])
        let again = try await AidesService(host: f.service.host)
        let saved = await again.store.snapshot()
        let reread = try saved.currentChatDocument(chatID: f.chat.id, device: f.owner)
        #expect(reread.entries.map(\.text) == shown.entries.map(\.text) + ["Add a question.", "Added."])
        #expect(saved.context.requests[next] != nil)
        try await again.store.inspect { _, tx in
            let raw = try #require(try tx.rows("SELECT payload FROM state WHERE id=1").first)
            #expect(raw.range(of: Data("\"contextVisibility\"".utf8)) == nil)
        }
    }

    @Test func directReplyUsesTheStoredSummaryWithoutGrantingDocumentActions() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let origin = try await seed(f)
        _ = try await run(f, service: f.service, text: "Keep a short note.", script: [read, compress, answer, "Saved."])
        let chat = ContinuityConversation(fixture: f)
        let claim = try await chat.submit("Continue.", peer: true)
        let direct = try await chat.plan(claim)
        let body = try direct.input.reviewableText()
        #expect(!body.contains("old lighthouse"))
        #expect(!direct.input.history.contains { $0.sourceMessageID == origin })
        #expect(direct.input.blocks.filter { $0.text == "Pier 17" }.count == 1)
        #expect(direct.dependencies.document?.nonce == nil)
        let policy = DispatchPolicy(claim: claim, model: f.model, plan: direct, registry: chat.registry)
        var snapshot = await f.service.store.snapshot()
        try policy.validate(snapshot)
        snapshot.context.forgotten[origin] = true
        #expect(throws: (any Error).self) { try policy.validate(snapshot) }
        try await chat.complete(claim, direct, answer: "OK.")
        let current = await f.service.store.snapshot()
        var selected = TurnSelection(revision: try #require(current.contextRevision))
        selected.modelID = f.model.id
        selected.preferenceRevision = current.app.settings.preferenceRevision
        selected.messageOnly = true
        let input = NewMessage(text: "Just this.", modelID: f.model.id, approveCloud: false,
            cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil,
            toolkitResourceID: nil, toolkitMailAccountID: nil, selection: selected,
            expectedRoute: ChatModelRoute(f.model, in: current.app), requestID: UUID())
        _ = try await f.service.message(in: f.chat.id, input: input, deviceID: f.peer)
        let independent = try #require(try await f.service.store.claimQueuedReply())
        let alone = try await chat.plan(independent)
        #expect(alone.input.history.isEmpty)
        #expect(try !alone.input.reviewableText().contains("Pier 17"))
    }

    @Test func liveReaderReplacesOnlyACommittedChangeWithoutExposingThePendingQuestion() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        _ = try await seed(f)
        let chatID = f.chat.id, reader = f.owner
        let original = "By the old lighthouse near Pier 17."
        let (first, _) = try await run(f, service: f.service, text: "Organize the note.",
            script: [read, compress, answer, "Saved."], observe: { step, snapshot in
                let view = try snapshot.currentChatDocument(chatID: chatID, device: reader)
                #expect(!view.entries.contains { $0.text == "Organize the note." })
                #expect(view.entries.last?.text == (step < 2 ? original : "Pier 17"))
            })
        let updated = compress.replacingOccurrences(of: "Pier 17", with: "Meeting at Pier 17")
        let (second, _) = try await run(f, service: f.service, text: "Revise the note.",
            script: [read, updated, answer, "Revised."])
        let other = try await AidesService(host: f.service.host)
        let before = await other.store.snapshot()
        let revised = try before.currentChatDocument(chatID: chatID, device: f.peer)
        #expect(revised.entries.filter { $0.role == nil }.map(\.text) == ["Meeting at Pier 17"])
        #expect(!revised.entries.contains { $0.text == original })
        try #require(revised.entries.count > 14)
        #expect(revised.entries[14].text == "Meeting at Pier 17")
        #expect(before.context.requests[first]?.documentChanges?.first?.summary == "Pier 17")
        var withdrawn = before
        let later = try #require(before.context.requests[second])
        withdrawn.context.forgotten[later.origin] = true
        let unavailable = try withdrawn.currentChatDocument(chatID: chatID, device: reader)
        #expect(!unavailable.entries.contains { $0.role == nil })
        #expect(unavailable.entries.contains { $0.text == original })
        let restore = #"{"context":{"version":"$V","restore":"t8"}}"#
        _ = try await run(f, service: other, text: "Restore this note.", script: [restore, answer, "Restored."])
        let last = try await AidesService(host: f.service.host)
        let live = await last.store.snapshot()
        for device in [reader, f.peer] {
            let view = try live.currentChatDocument(chatID: chatID, device: device)
            #expect(view.entries.filter { $0.text == original }.count == 1)
            #expect(!view.entries.contains { $0.role == nil })
            #expect(view.entries.last?.text == "Restored.")
        }
    }

    @Test func twoAppliedChangesSurviveHistorySearchCompressionAndRestart() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let input = ["Pack for Atlas071.", "Use Birch082 instead.", "Correction, use Cobalt093."]
        let claim = try await chat.submit(input[0])
        for change in input.dropFirst() { _ = try await f.sendFollowUp(to: claim, mode: .steer, change) }
        let gateway = ModelGateway(host: f.service.host, store: f.service.store, chatGPT: f.service.chatGPT,
                                   localModels: f.service.localModels, client: ModelClient())
        let runtime = AgentRuntime(claim, gateway: gateway, notifications: ReplyNotifications(),
                                   registry: chat.registry, useLoop: true)
        try #require(await ModelClient.$stubReceiver.withValue({ request in
            let planning = Flagship.Frame.isLookup(request.context.applicationInstructions)
            return ModelOutput(text: planning ? #"{"action":"answer"}"# : "Received.", inputTokens: 12, outputTokens: 5)
        }) { await runtime.run() } == .completed)
        // A previously switched-off exchange is an ordinary saved
        // exchange, including both of its already accepted amendments.
        let retired = try AppJSON.encoder().encode([claim.origin: 0])
        try await f.service.store.auxiliary { _, tx in
            let payload = try #require(try tx.rows("SELECT payload FROM state WHERE id=1").first)
            var header = try #require(JSONSerialization.jsonObject(with: payload) as? [String: Any])
            header["contextVisibility"] = try JSONSerialization.jsonObject(with: retired)
            try tx.write("UPDATE state SET payload=? WHERE id=1", [.blob(try JSONSerialization.data(withJSONObject: header))])
        }
        let upgrade = try await AidesService(host: f.service.host)
        let migrated = await upgrade.store.snapshot()
        let viewAfterUpgrade = try migrated.currentChatDocument(chatID: f.chat.id, device: f.owner)
        #expect(viewAfterUpgrade.entries.map(\.text) == input + ["Received."])
        let recent = try await chat.reply("Continue.", answer: "Ready.")
        let combined = try ModelContext.priorUserText(input[0], updates: Array(input.dropFirst()))
        #expect(recent.plan.input.history.first?.text == combined)
        _ = try await seed(f)
        let reopened = try await AidesService(host: f.service.host)
        let (_, frames) = try await run(f, service: reopened, text: "Find the route.", script: [
            #"{"requests":[{"op":"search_history","query":"Atlas071"}]}"#,
            #"{"requests":[{"op":"search_history","query":"Cobalt093"}]}"#,
            #"{"context":{"version":"$V","read":"t1","offset":0}}"#,
            #"{"context":{"version":"$V","compress":"t1","summary":"Destination confirmed."}}"#,
            answer, "Organized."])
        #expect(try frames[1].reviewableText().contains("Atlas071"))
        #expect(try frames[2].reviewableText().contains("Cobalt093"))
        let original = "User\n" + input.joined(separator: "\nUser\n") + "\nAssistant\nReceived."
        #expect(frames[3].blocks.first?.text == original)
        let state = await reopened.store.snapshot()
        let summary = try state.currentChatDocument(chatID: f.chat.id, device: f.owner)
        #expect(summary.entries.first?.role == nil && summary.entries.first?.text == "Destination confirmed.")
        let restored = try await AidesService(host: f.service.host)
        let (_, readBack) = try await run(f, service: restored, text: "Undo the summary.", script: [
            #"{"context":{"version":"$V","restore":"t1"}}"#, answer, "Restored."])
        #expect(try #require(readBack.last).blocks.contains { $0.text == original })
        let final = await restored.store.snapshot()
        let view = try final.currentChatDocument(chatID: f.chat.id, device: f.peer)
        #expect(Array(view.entries.prefix(4).map(\.text)) == input + ["Received."])
    }

    @Test func differentHistoryQueriesAndExplicitReadsStayTogetherAtTheReceiver() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let clues = ["Prairie481 Tide42", "Barley532 Post86", "Orchid963 Dock25",
                     "Parcel284 Crate54", "Forest135 Beacon14"]
        for clue in clues {
            _ = try await chat.reply(String(repeating: "Ordinary papers in the workshop. ", count: 74) +
                clue + String(repeating: " More folders.", count: 176), answer: "OK")
        }
        _ = try await seed(f)
        let searches = clues.map { clue in
            #"{"requests":[{"op":"search_history","query":"\#(clue.split(separator: " ")[0])"}]}"#
        }
        let reads = ["g4", "g5", "g4"].map { id in
            #"{"context":{"version":"$V","read":"\#(id)","offset":0}}"#
        }
        let (id, frames) = try await run(f, service: f.service, text: "Compare my workshop records.",
                                       script: searches + reads + [answer, "Done."])
        for (index, input) in frames.enumerated() where index >= searches.count {
            let actual = try input.reviewableText()
            for clue in clues { #expect(actual.contains(clue), "missing in frame \(index)") }
            if index < frames.count - 1 {
                #expect(input.currentMessage.text == "Compare my workshop records.")
                let pages = input.blocks.filter { $0.citation.hasPrefix("read-g") }
                #expect(Set(pages.map(\.citation)).count == pages.count)
            }
        }
        let state = await f.service.store.snapshot()
        for device in [f.owner, f.peer] {
            let calls = try state.contextDocumentCalls(for: id, device: device)
            let call = try #require(calls.dropLast().last)
            let view = try state.contextDocument(for: id, device: device, call: call)
            for clue in clues {
                #expect(view.sections.contains { $0.loaded && $0.detail == .toolResult && $0.text?.contains(clue) == true })
            }
        }
    }

    @Test func compressOwnVersionRestoreAfterReloadAndProveEveryReader() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let original = try await seed(f)
        let (task, frames) = try await run(f, service: f.service, text: "Organize the ferry note.",
                                           script: [read, compress, answer, "Recorded."])
        #expect(frames[0].applicationInstructions.contains("t1…t8"))
        #expect(frames[1].blocks.map(\.citation) == ["original-t8", DeviceTurn.citation] && frames[1].history.isEmpty && frames[1].preference == nil)
        #expect(frames[1].blocks.first?.text.contains("old lighthouse") == true)
        for input in frames.suffix(2) {
            #expect(input.blocks.contains { $0.text == "Pier 17" })
            #expect(try !input.reviewableText().contains("old lighthouse"))
        }
        let service = try await AidesService(host: f.service.host)
        #expect(frames.last?.applicationInstructions.contains("Chat context update confirmed for this request: t8 summary saved.") == true)
        #expect(!frames[0].applicationInstructions.contains("Chat context update confirmed"))
        let before = await service.store.snapshot()
        let owner = try #require(before.context.requests[task])
        let edit = try #require(owner.documentChanges?.first)
        #expect(edit.source.user == original)
        for device in [f.owner, f.peer] {
            let view = try before.contextDocument(for: task, device: device)
            let summary = try #require(view.sections.first { $0.summarized && $0.loaded })
            #expect(summary.text == "Pier 17")
            #expect(summary.originals.map(\.id) == [edit.source.user, edit.source.reply])
        }
        var hidden = before
        try hidden.removeFixtureExchange(containing: original)
        let redacted = try hidden.contextDocument(for: task, device: f.owner)
        #expect(!redacted.sections.contains { $0.summarized || $0.text?.contains("Pier 17") == true })
        let (later, restore) = try await run(f, service: service, text: "Open the original.",
            script: [#"{"context":{"version":"$V","restore":"t8"}}"#, answer, "Original restored."])
        #expect(restore[0].blocks.contains { $0.text == "Pier 17" })
        #expect(restore[1].blocks.contains { $0.text.contains("old lighthouse") })
        #expect(try restore[2].reviewableText().contains("old lighthouse"))
        #expect(restore[2].applicationInstructions.contains("Chat context update confirmed for this request: t8 original restored."))
        #expect(!restore[2].applicationInstructions.contains("summary saved"))
        let after = await service.store.snapshot()
        #expect(after.context.requests[later]?.documentChanges?.count == 1)
        #expect(after.context.requests[later]?.documentChanges?.first?.summary == nil)
        #expect(try after.contextDocument(for: task, device: f.peer).sections.contains { $0.summarized && $0.loaded })
    }

    @Test(arguments: [false, true])
    func openedOriginalSurvivesAnswerAndResume(resume: Bool) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        _ = try await seed(f)
        _ = try await run(f, service: f.service, text: "Organize the note.",
                          script: [read, compress, answer, "Recorded."])
        let service = try await AidesService(host: f.service.host)
        let actions = [read] + (resume ? [#"{"context":{"version":"$V","resume":true}}"#] : [])
        let (task, frames) = try await run(f, service: service, text: "Find the landmark again.",
                                          script: actions + [answer, "The old lighthouse."])
        for frame in frames.dropFirst() {
            #expect(try frame.reviewableText().contains("old lighthouse"))
        }
        #expect(frames.allSatisfy { !$0.applicationInstructions.contains("Chat context update confirmed") })
        let state = await service.store.snapshot()
        #expect(state.context.requests[task]?.documentChanges == nil)
        for device in [f.peer, f.owner] {
            let view = try state.contextDocument(for: task, device: device)
            #expect(view.sections.contains { $0.loaded && !$0.summarized && $0.text?.contains("old lighthouse") == true })
            #expect(view.sections.contains { $0.loaded && $0.summarized && $0.text == "Pier 17" })
        }
    }

    @Test func readAcrossIssuedSlotsWithoutMixingOrEditingOriginals() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        _ = try await seed(f)
        _ = try await run(f, service: f.service, text: "Keep a shorter record.", script: [read, compress, answer, "Recorded."])
        let reopened = try await AidesService(host: f.service.host)
        let first = read.replacingOccurrences(of: "t8", with: "t1")
        let back = #"{"context":{"version":"$V","resume":true}}"#
        let (id, frames) = try await run(f, service: reopened, text: "Compare two entries.", script: [
            read, first, back, answer, "I read both."
        ])
        let initial = frames[0].applicationInstructions
        #expect(initial.contains("Readable: t1…t9"))
        #expect(initial.contains("Summarized=t8") && initial.contains("Summaries here=t8"))
        #expect(initial.contains("Opened earlier=-"))
        #expect(initial.contains("Not here=t1-t7,t9"))
        for i in [1, 2] {
            let page = frames[i], handle = i == 1 ? "t8" : "t1"
            let rules = page.applicationInstructions
            #expect(rules.contains("Read any listed t ID") && rules.contains(#""resume":true"#))
            #expect(rules.contains("Originals here=" + handle) && rules.contains("Summaries here=-"))
            #expect(page.blocks.map(\.citation) == ["original-" + handle, DeviceTurn.citation])
            #expect(page.history.isEmpty && page.preference == nil)
            #expect(!rules.contains("lighthouse") && !rules.contains("Timber"))
        }
        #expect(frames[2].applicationInstructions.contains("Opened earlier=t8"))
        #expect(frames[2].applicationInstructions.contains("Not here=t2-t9"))
        #expect(try !frames[2].reviewableText().contains("Pier 17"))
        #expect(try !frames[1].reviewableText().contains("Timber"))
        let resumed = frames[3].applicationInstructions
        #expect(resumed.contains("Opened earlier=t1,t8") && resumed.contains("Originals here=t1,t8"))
        #expect(resumed.contains("Not here=t2-t7,t9") && resumed.contains("Summaries here=t8"))
        for input in frames.suffix(2) {
            let contents = try input.reviewableText()
            #expect(contents.contains("Independent record 1") && contents.contains("old lighthouse"))
        }
        let state = await reopened.store.snapshot()
        #expect(state.context.requests[id]?.documentChanges == nil)
        for device in [f.owner, f.peer] {
            let view = try state.contextDocument(for: id, device: device, call: state.contextDocumentCalls(for: id, device: device)[2])
            #expect(view.sections.contains { $0.loaded && $0.text?.contains("Independent record 1") == true })
            #expect(!view.sections.contains { $0.loaded && $0.text?.contains("old lighthouse") == true })
        }
    }

    @Test func isolatedDirectoryNeverAuthorizesASiblingEditOrAPrefixTransfer() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        _ = try await seed(f)
        _ = try await run(f, service: f.service, text: "Shorten it.", script: [read, compress, answer, "Saved."])
        let first = read.replacingOccurrences(of: "t8", with: "t1")
        let (id, frames) = try await run(f, service: f.service, text: "Check my notes.", script: [
            first, read.replacingOccurrences(of: "$V", with: "old"), compress,
            #"{"context":{"version":"$V","restore":"t8"}}"#,
            #"{"context":{"version":"$V","read":"t8","offset":2,"summary":"a"}}"#,
            #"{"context":{"version":"$V","read":"t10"}}"#,
            #"{"context":{"version":"$V","read":"g1"}}"#,
            #"{"context":{"version":"$V","read":"t8"},"action":"answer"}"#,
            read, answer, "Read only."
        ])
        for frame in frames[1...8] {
            #expect(frame.blocks.first?.citation == "original-t1")
            #expect(!frame.blocks.contains { $0.citation == "reading-prefix" })
        }
        #expect(frames[9].blocks.first?.citation == "original-t8")
        let state = await f.service.store.snapshot()
        #expect(state.context.requests[id]?.documentChanges == nil)
    }

    @Test func directoryRechecksUnopenedSlotsAndRemovesStatusAfterRefit() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let first = try await chat.reply("Open report", answer: "Records about a warehouse.")
        let second = try await chat.reply("Another report", answer: "Records about a pier.")
        let claim = try await chat.submit("Look at the first file.", peer: true)
        let store = f.service.store
        let snapshot = await store.snapshot()
        let pin = try #require(snapshot.context.requests[claim.run.id])
        let base = try ChatContextPreparation.prepare(work: claim.run, model: f.model, snapshot: snapshot)
        var session = try await TurnSession(pin, latest: fixedState(snapshot), work: claim.run, model: f.model,
            registry: chat.registry, base: base, componentStore: store, componentHost: f.service.host)
        session.documentCursor.reading = (first.claim.run.id, 0)
        let original = try #require(try session.documentPage(model: f.model))
        let menu = try #require(original.dependencies.document)
        #expect(menu.directory?.count == 2)
        try original.dependencies.validate(pin, state: snapshot, registry: chat.registry, input: original.input)
        var withdrawn = snapshot
        try withdrawn.removeFixtureExchange(containing: second.claim.origin)
        let live = try withdrawn.liveDocument(pin)
        #expect(live.revision == menu.revision && live.pairs.count == 1)
        #expect(throws: StorageError.self) {
            try original.dependencies.validate(pin, state: withdrawn, registry: chat.registry, input: original.input)
        }

        let part = try #require(menu.fragments.values.first)
        session.documentCursor.reading = nil
        // Mirror the resume receipt that requests a new planning frame.
        session.documentCursor.message = "Back at the menu. This return did not edit the document."
        session.documentCursor.opened = [part]
        session.documentCursor.earlier[part.source] = IndexSet(integersIn: part.start..<part.end)
        var plan = try session.plan(.lookup, model: f.model)
        #expect(plan.input.applicationInstructions.contains("Originals here=t1"))
        let before = try #require(plan.dependencies.document?.nonce)
        try #require(try plan.trimOptional())
        #expect(plan.input.applicationInstructions.contains("Document pages trimmed."))
        #expect(!plan.input.applicationInstructions.contains("Originals here=t1"))
        #expect(plan.input.applicationInstructions.contains("Readable: t1…t2"))
        #expect(plan.input.applicationInstructions.contains(before))
        #expect(plan.dependencies.document?.fragments.isEmpty == true)
        try plan.dependencies.validate(pin, state: snapshot, registry: chat.registry, input: plan.input)
    }

    @Test func switchingFromAPartialReadClearsTheRunningAbstract() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        try await chat.reply("Harbour log", answer: String(repeating: "Tide records 水位。", count: 10000))
        try await chat.reply("Depot log", answer: "Sealed packages.")
        let (task, frames) = try await run(f, service: f.service, text: "Check the two logs.", script: [], observe: nil) { i, frame in
            switch i {
            case 0: return #"{"context":{"version":"$V","read":"t1","offset":0}}"#
            case 1:
                let offset = frame.blocks.first?.text.utf8.count ?? 0
                return #"{"context":{"version":"$V","read":"t1","offset":\#(offset),"summary":"Earlier tides"}}"#
            case 2: return #"{"context":{"version":"$V","read":"t2","offset":0}}"#
            case 3: return #"{"action":"answer"}"#
            default: return "Done."
            }
        }
        try #require(frames.count == 5)
        let bytes = try #require(frames[1].blocks.first?.text.utf8.count)
        #expect(frames[2].applicationInstructions.contains("Opened earlier=t1[0..<\(bytes)/"))
        #expect(frames[2].blocks.contains { $0.citation == "reading-prefix" && $0.text == "Earlier tides" })
        #expect(frames[3].blocks.map(\.citation) == ["original-t2", DeviceTurn.citation])
        #expect(try !frames[3].reviewableText().contains("Earlier tides"))
        #expect(try !frames[3].reviewableText().contains("Tide records"))
        let state = await f.service.store.snapshot()
        #expect(state.context.requests[task]?.documentChanges == nil)
    }

    @Test func committedRestoreReturnsToToolsAndSurvivesRejectedChoices() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        _ = try await seed(f)
        _ = try await run(f, service: f.service, text: "Save a short entry.",
                          script: [read, compress, answer, "Done."])
        let service = try await AidesService(host: f.service.host)
        let action = #"{"context":{"version":"$V","restore":"t8"}}"#
        let back = #"{"context":{"version":"$V","resume":true}}"#
        let (id, frames) = try await run(f, service: service, text: "Restore the full entry.",
            script: [action, "not an object", "[]", action, read, "invalid", "invalid", back, answer, "Original restored."])
        #expect(frames[0].blocks.contains { $0.text == "Pier 17" })
        for frame in frames[1...8] {
            #expect(frame.applicationInstructions.contains("Document changes this turn: t8 original restored."))
            #expect(!frame.blocks.contains { $0.text == "Pier 17" })
            #expect(frame.blocks.contains { $0.text.contains("old lighthouse") })
        }
        for i in [1, 2, 3, 4, 8] {
            let frame = frames[i]
            #expect(!frame.applicationInstructions.contains("Only t8 is open here"))
            #expect(frame.applicationInstructions.contains("Summarized=-"))
            #expect(frame.blocks.contains { $0.citation.hasPrefix("context-t8-original-0-") })
        }
        for i in [6, 7] {
            let rules = frames[i].applicationInstructions
            #expect(rules.contains("No valid JSON decision object"))
            #expect(rules.contains(#""resume":true"#) && rules.contains(#"{"action":"answer"}"#))
            #expect(!rules.contains("Nothing ran."))
        }
        #expect(frames[4].applicationInstructions.contains("Check current handles"))
        let final = try #require(frames.last)
        #expect(try final.reviewableText().contains("old lighthouse"))
        #expect(final.applicationInstructions.contains("Chat context update confirmed for this request: t8 original restored."))
        let state = await service.store.snapshot()
        let edits = try #require(state.context.requests[id]?.documentChanges)
        #expect(edits.count == 1 && edits.first?.summary == nil)
        let next = try await AidesService(host: f.service.host)
        let (_, later) = try await run(f, service: next, text: "Check it again.", script: [read, answer, "OK."])
        #expect(later[1].blocks.first?.text.contains("old lighthouse") == true)
        #expect(later.allSatisfy { !$0.applicationInstructions.contains("Document changes this turn:") })
    }

    @Test func staleOrWithdrawnRestoresCannotReviveContent() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let source = try await seed(f)
        _ = try await run(f, service: f.service, text: "File the shorter note.",
                          script: [read, compress, answer, "Filed."])
        let service = try await AidesService(host: f.service.host)
        let action = #"{"context":{"version":"$V","restore":"t8"}}"#
        let (failed, frames) = try await run(f, service: service, text: "Check the old request.",
            script: [action.replacingOccurrences(of: "$V", with: "expired"), answer, "No change."])
        #expect(frames[1].applicationInstructions.contains("Check current handles"))
        #expect(frames.allSatisfy { !$0.applicationInstructions.contains("original restored") })
        #expect(frames.last?.blocks.contains { $0.text == "Pier 17" } == true)
        try await service.store.update { state in
            try state.removeFixtureExchange(containing: source)
            state.revise()
        }
        let (denied, unavailable) = try await run(f, service: service, text: "Check now.",
            script: [action, answer, "No change."])
        for frame in unavailable {
            let wire = try frame.reviewableText()
            #expect(!wire.contains("old lighthouse") && !wire.contains("Pier 17"))
            #expect(!wire.contains("original restored"))
        }
        let state = await service.store.snapshot()
        for task in [failed, denied] {
            #expect(state.context.requests[task]?.documentChanges == nil)
        }
    }

    @Test func onlyTheSurvivingDocumentChangeIsConfirmed() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        _ = try await seed(f)
        let (task, frames) = try await run(f, service: f.service, text: "Organize, then restore.",
            script: [read, compress, #"{"context":{"version":"$V","restore":"t8"}}"#, answer, "Restored."])
        let state = await f.service.store.snapshot()
        let pin = try #require(state.context.requests[task])
        let edits = try #require(pin.documentChanges)
        #expect(edits.map(\.summary) == ["Pier 17", nil])
        let final = try #require(frames.last)
        #expect(final.applicationInstructions.contains("Chat context update confirmed for this request: t8 original restored."))
        #expect(!final.applicationInstructions.contains("summary saved"))
        #expect(!final.blocks.contains { $0.text == "Pier 17" })
        let work = try #require(state.runs.first { $0.id == task })
        func book(_ snapshot: ServerState) throws -> WorkingDocument {
            let chat = try #require(snapshot.app.chats.first { $0.id == pin.scope.chatID })
            let index = try #require(chat.messages.firstIndex { $0.id == pin.origin })
            let history = ChatHistory(snapshot, chat: chat, before: index, work: work, local: true)
            return WorkingDocument(pin, state: snapshot, history: history, device: pin.deviceID)
        }
        let restored = try #require(edits.last)
        #expect(try book(state).confirmations.map(\.call) == [restored.call])
        var missing = state
        missing.context.calls[restored.call] = nil
        #expect(try book(missing).confirmations.isEmpty)
        var hidden = state
        try hidden.removeFixtureExchange(containing: restored.source.user)
        #expect(try book(hidden).confirmations.isEmpty)
    }

    @Test func correctionAfterAStoredSummaryCanBeRecheckedAfterRestart() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let original = try await seed(f)
        let (writer, _) = try await run(f, service: f.service, text: "Organize the note.",
                                        script: [read, compress, answer, "Recorded."])
        let correction = "Correction: we are gathering at Pier 29 instead of 17."
        let (amended, _) = try await run(f, service: f.service, text: correction,
                                         script: [answer, "Meeting at Pier 29."])
        let reopened = try await AidesService(host: f.service.host)
        let (task, frames) = try await run(f, service: reopened, text: "Where should we gather?",
                                          script: [answer, "Pier 29."])
        let sent = try #require(frames.last)
        #expect(sent.history.contains { $0.text == correction })
        #expect(sent.history.contains { $0.sourceMessageID == amended && $0.text == "Meeting at Pier 29." })
        let state = await reopened.store.snapshot()
        let author = try #require(state.context.requests[writer]?.origin)
        for device in [f.peer, f.owner] {
            let view = try state.contextDocument(for: task, device: device)
            #expect(view.sections.contains { $0.loaded && $0.text == correction })
            #expect(view.sections.contains { $0.loaded && $0.text == "Meeting at Pier 29." })
            for denied in [original, author] {
                var hidden = state
                try hidden.removeFixtureExchange(containing: denied)
                let later = try hidden.contextDocument(for: task, device: device)
                #expect(!later.sections.contains { $0.summarized })
                #expect(later.sections.contains { $0.text == "Meeting at Pier 29." })
                let current = try hidden.currentChatDocument(chatID: f.chat.id, device: device)
                #expect(!current.entries.contains { $0.role == nil })
                #expect(current.entries.contains { $0.text == correction })
                #expect(current.entries.contains { $0.text == "Meeting at Pier 29." })
            }
        }
    }

    @Test(arguments: [false, true])
    func singleExchangeLargerThanWindowNeedsContinuousPageEvidence(carry: Bool) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let text = String(repeating: "Tide records and movement. 水位。", count: 2310)
        let long = "First: 12. " + text + "Middle: 16. " + text + "Last: 10."
        let chat = ContinuityConversation(fixture: f)
        try await chat.reply("Record from the harbour", answer: long)
        let (task, frames) = try await run(f, service: f.service, text: "Inspect the long exchange.", script: [], observe: nil) { index, frame in
            if index == 0 { return #"{"context":{"version":"$V","read":"t1","offset":0}}"# }
            guard let page = frame.blocks.first(where: { $0.citation == "original-t1" }) else {
                return frame.applicationInstructions.contains(#""version":""#) ? #"{"action":"answer"}"# : "Finished."
            }
            if index > 9 || frame.applicationInstructions.contains("No change. A whole exchange") {
                return #"{"action":"answer"}"#
            }
            let pieces = page.label.components(separatedBy: "next offset ")
            if pieces.count == 2 {
                let part = carry ? #","summary":"Earlier tide records""# : ""
                return #"{"context":{"version":"$V","read":"t1","offset":\#(pieces[1])\#(part)}}"#
            }
            return #"{"context":{"version":"$V","compress":"t1","summary":"All tide records"}}"#
        }
        let pages = frames.compactMap { frame in frame.blocks.first { $0.citation == "original-t1" } }
        try #require(pages.count >= 2)
        #expect(pages.first?.label.contains("next offset ") == true)
        let state = await f.service.store.snapshot()
        if carry {
            let complete = pages.map(\.text).joined().contains(long)
            #expect(complete)
            #expect(state.context.requests[task]?.documentChanges?.first?.summary == "All tide records")
            #expect(frames.last?.blocks.contains { $0.text == "All tide records" } == true)
        } else {
            #expect(frames.contains { $0.applicationInstructions.contains("No change. A whole exchange") })
            #expect(state.context.requests[task]?.documentChanges == nil)
        }
    }

    @Test func fullPageReservesRoomForTheCurrentCorrectionAndAuthenticatesTheExcerpt() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let long = String(repeating: "Tide at the pier. 水位。", count: 7700)
        let prior = try await chat.reply("Harbour log", answer: long)
        let claim = try await chat.submit("Read my log.", peer: true)
        let store = f.service.store
        let snapshot = await store.snapshot()
        let pin = try #require(snapshot.context.requests[claim.run.id])
        let base = try ChatContextPreparation.prepare(work: claim.run, model: f.model, snapshot: snapshot)
        var turn = try await TurnSession(pin, latest: fixedState(snapshot), work: claim.run, model: f.model,
            registry: chat.registry, base: base, componentStore: store, componentHost: f.service.host)
        let source = prior.claim.run.id
        turn.windowMeter = try DispatchPolicy.meter(claim: claim, model: f.model, purpose: .lookup, in: snapshot)
        turn.documentCursor.reading = (source, 0)
        let first = try turn.documentPage(model: f.model)
        let before = try #require(first?.input.blocks.first)
        try #require(before.label.contains("next offset"))
        let correction = "Address the winter entry instead. " + String(repeating: "Keep units in metres. ", count: 40) + "Use UTC."
        try await f.sendFollowUp(to: claim, mode: .steer, correction)
        let live = await store.snapshot()
        let updates = try turn.syncSteering(in: live)
        let current = try #require(live.context.requests[claim.run.id])
        let receipt = try DispatchPolicy.meter(claim: claim, model: f.model, purpose: .lookup, in: live)
        let meter = try #require(receipt)
        turn.windowMeter = meter
        turn.documentCursor.reading = (source, 0)
        let raw = try turn.documentPage(model: f.model)
        let plan = try #require(raw).incorporating(updates, model: f.model).metered(meter)
        let page = try #require(plan.input.blocks.first)
        #expect(page.text.utf8.count < before.text.utf8.count)
        #expect(page.label.contains("next offset " + String(page.text.utf8.count)))
        #expect(plan.input.userUpdates == [correction])
        #expect(plan.publicMeter(in: plan.input) != nil)
        #expect(ContextBudget(model: f.model, purpose: .lookup).accommodates(plan.input))
        try plan.dependencies.validate(current, state: live, registry: chat.registry, input: plan.input)
        let swapped = ContextBlock(.progress, citation: page.citation, label: page.label, text: "Different content")
        for replacement in [[swapped], [page, page], []] {
            let changed = plan.input.including(replacement, localOnly: true, removalOrder: [])
            #expect(throws: StorageError.self) {
                try plan.dependencies.validate(current, state: live, registry: chat.registry, input: changed)
            }
        }
    }

    @Test func staleMixedAndUnseenSourceAreNotEdits() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        _ = try await seed(f)
        let (task, frames) = try await run(f, service: f.service, text: "Check an earlier entry.",
            script: [compress, read.replacingOccurrences(of: "$V", with: "stale"),
                #"{"context":{"version":"$V","read":"t8"},"action":"answer"}"#,
                read, compress.replacingOccurrences(of: "t8", with: "t1"),
                #"{"context":{"version":"$V","resume":true}}"#, answer, "No changes."])
        #expect(frames[5].applicationInstructions.contains("Check current handles"))
        #expect(frames.allSatisfy { !$0.applicationInstructions.contains("Chat context update confirmed") })
        let after = await f.service.store.snapshot()
        #expect(after.context.requests[task]?.documentChanges == nil)
    }
}
#endif
