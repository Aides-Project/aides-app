import AidesCore
import AidesExecution
import Foundation
import Testing
@testable import AidesServer
#if DEBUG
import Synchronization
import Vapor
#endif

struct ToolContextDocumentTests {
    #if DEBUG
    @Test func liveMemoryPageExpiresWithoutAnyWorkspaceWrite() async throws {
        try await WorkspaceSessionTests.isolated { app, service in
            let owner = try await service.pair(code: service.host.createInvite(), name: "Desk")
            let peer = try await service.pair(code: service.host.createInvite(), name: "Peer")
            let chat = Chat(title: "Expiry", role: .task)
            let model = ModelProfile(name: "Local", kind: .mock, endpoint: "", model: "context-fixture")
            let value = "Orchid302 lives in cabinet 7."
            let expires = Date(timeIntervalSince1970: ceil(Date.now.timeIntervalSince1970) + 3)
            try await service.store.update { state in
                state.app.chats = [chat]
                state.app.models = [model]
                state.revise()
                var note = ContextNote(scope: .global, value: value)
                note.expires = expires
                try state.editMemory(.init(state.memorySettings.revision, .save(note)), device: owner.deviceID)
            }
            let message = NewMessage(text: "Read the stored note.", modelID: model.id, approveCloud: false,
                cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil,
                toolkitResourceID: nil, toolkitMailAccountID: nil)
            _ = try await service.message(in: chat.id, input: message, deviceID: owner.deviceID)
            let claim = try #require(try await service.store.claimQueuedReply())
            let gateway = ModelGateway(host: service.host, store: service.store, chatGPT: service.chatGPT,
                                       localModels: service.localModels, client: ModelClient())
            let runtime = AgentRuntime(claim, gateway: gateway, notifications: ReplyNotifications(),
                registry: .init(workspace: service.host.directory), useLoop: true)
            let frames = Mutex<[ModelContext]>([])
            let result = await ModelClient.$stubReceiver.withValue({ request in
                let input = request.context
                let stage = frames.withLock { $0.append(input); return $0.count }
                let text: String
                switch stage {
                case 1: text = #"{"requests":[{"op":"search_memory","query":"Orchid302"}]}"#
                case 2:
                    let version = input.applicationInstructions.components(separatedBy: #""version":""#).last?.prefix(12) ?? ""
                    text = #"{"context":{"version":"\#(version)","read":"g1","offset":0}}"#
                case 3: text = #"{"action":"answer"}"#
                default: text = "Finished."
                }
                return ModelOutput(text: text, inputTokens: 25, outputTokens: 10)
            }) { await runtime.run() }
            let received = frames.withLock { $0 }
            try #require(result == .completed && received.count == 4)
            #expect(received[2].blocks.contains { $0.citation == "read-g1" && $0.text == value })
            let task = claim.run.id
            let state = await service.store.snapshot()
            let ids = try state.contextDocumentCalls(for: task, device: peer.deviceID)
            try #require(ids.count == 4)
            let call = ids[2]
            let path = "/api/v1/threads/\(chat.id)/context-document?task=\(task)&call=\(call)"
            let before = try state.contextDocument(for: task, device: peer.deviceID, call: call)
            try #require(before.expiresAt == expires)
            let sender = try state.contextDocument(for: task, device: owner.deviceID, call: call)
            #expect(sender.expiresAt == expires)
            #expect(sender.sections.contains { $0.kind == .memory && $0.text == value && $0.loaded })
            let remaining = Int((expires.timeIntervalSinceNow * 1000).rounded(.down))
            let first = try await WorkspaceSessionTests.send(app, .GET, path, token: peer.token)
            try #require(first.status == .ok)
            let firstBody = try #require(first.body.data)
            let document = try AppJSON.decoder().decode(ChatContextDocument.self, from: firstBody)
            let lifetime = try #require(document.validForMilliseconds)
            #expect(lifetime > 0 && lifetime <= remaining)
            #expect(document.revision == before.revision)
            #expect(document.sections.contains {
                $0.state == .retained && $0.kind == .memory && $0.detail == .toolResult && $0.text == value
            })
            // Keep the same snapshot as well as the same URL. The only
            // change is the passage of the original note's wall-clock expiry.
            try await Task.sleep(for: .seconds(max(0, expires.timeIntervalSinceNow) + 0.02))
            let after = try state.contextDocument(for: task, device: peer.deviceID, call: call)
            #expect(after.expiresAt == nil && after.revision != before.revision)
            #expect(!after.sections.contains { $0.text?.contains("Orchid302") == true })
            let withdrawn = try state.contextDocument(for: task, device: owner.deviceID, call: call)
            #expect(withdrawn.expiresAt == nil && withdrawn.revision != sender.revision)
            #expect(!withdrawn.sections.contains { $0.text?.contains("Orchid302") == true })
            let cursor = path + "&revision=\(before.revision)&page=0"
            let stale = try await WorkspaceSessionTests.send(app, .GET, cursor, token: peer.token)
            #expect(stale.status == .conflict)
            let current = try await WorkspaceSessionTests.send(app, .GET, path, token: peer.token)
            try #require(current.status == .ok)
            let currentBody = try #require(current.body.data)
            let page = try AppJSON.decoder().decode(ChatContextDocument.self, from: currentBody)
            #expect(page.revision == after.revision && page.validForMilliseconds == nil)
            #expect(page.sections.contains { $0.kind == .memory && $0.state == .unavailable && $0.text == nil })
            #expect(!page.sections.contains { $0.text?.contains("Orchid302") == true })
            let final = await service.store.snapshot()
            #expect(final.app.revision == state.app.revision && final.context.calls.count == state.context.calls.count)
        }
    }
    #endif

    private func search(_ fixture: LookupFixture, memory: Bool = false) async throws -> TurnSession {
        var turn = try await fixture.session()
        // LookupFixture uses a value snapshot rather than opening a second live store.
        turn.workingDocument = WorkingDocument(fixture.pin, state: fixture.state, history: turn.history,
                                              device: fixture.pin.deviceID)
        _ = try turn.plan(.lookup, model: fixture.model)
        let request = memory
            ? #"{"requests":[{"op":"search_memory","query":"Offline"}]}"#
            : #"{"requests":[{"op":"search_resources","handle":"r1","query":"Offline"}]}"#
        _ = try await turn.evaluate(request, latest: fixedState(fixture.state))
        #expect(try turn.toolDocumentHandles() == ["g1"])
        return turn
    }

    @Test(arguments: [false, true])
    func readingAFoldReopensOnlyTheRequestedBytesWithoutUndoingTheFold(resume: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let body = "Offline evidence for the archive. Tail611 完整原件。"
        let f = try LookupFixture(root, contents: body)
        var turn = try await search(f)
        let menu = try turn.plan(.lookup, model: f.model)
        try turn.manageToolDocument("g1", action: "read", input: menu.input, dependencies: menu.dependencies)
        let read = try turn.plan(.lookup, model: f.model)
        let original = try #require(read.input.blocks.first { $0.citation == "read-g1" })
        let offset = try #require(original.text.range(of: "Tail611")).lowerBound
        let start = original.text[..<offset].utf8.count
        try turn.manageToolDocument("g1", action: "compress", summary: "Archive",
                                    input: read.input, dependencies: read.dependencies)
        let folded = try turn.plan(.lookup, model: f.model)
        #expect(!folded.input.blocks.contains { $0.text.contains("Tail611") })
        try turn.manageToolDocument("g1", action: "read", offset: start, input: folded.input,
                                    dependencies: folded.dependencies)
        let reopened = try turn.plan(.lookup, model: f.model)
        turn.toolDocument.acknowledge(reopened.input, dependencies: reopened.dependencies)
        var plans = [ContextPlan]()
        if resume { plans.append(try turn.plan(.lookup, model: f.model)) }
        plans.append(try turn.plan(.reply, model: f.model))
        var revoked = f.state
        revoked.bindings?.removeAll { $0.id == f.first.binding }
        for plan in plans {
            #expect(plan.input.blocks.contains { $0.citation == "fold-g1" && $0.text == "Archive" })
            let pages = plan.input.blocks.filter { $0.citation.hasPrefix("read-g") }
            #expect(pages.map(\.text) == [String(original.text[offset...])])
            try plan.dependencies.validate(f.pin, state: f.state, registry: f.registry)
            #expect(throws: StorageError.self) {
                try plan.dependencies.validate(f.pin, state: revoked, registry: f.registry)
            }
        }
        #expect(f.audit.opened == [f.first.id])
    }

    @Test func disjointHitsOfTheSameMessageSurviveAnUnrelatedDirectoryWithoutOpeningSiblings() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        var f = try LookupFixture(root)
        let space = String(repeating: "Ordinary paper. ", count: 120)
        let source = Message("Orchard166 crate. " + space + "Hidden912. " + space + "Forest294 dock. " + space, role: .user)
        f.state.app.chats[0].messages.insert(source, at: 0)
        var turn = try await f.session()
        turn.workingDocument = WorkingDocument(f.pin, state: f.state, history: turn.history, device: f.pin.deviceID)
        for query in ["Orchard166", "Forest294", "*"] {
            _ = try turn.plan(.lookup, model: f.model)
            _ = try await turn.evaluate(#"{"requests":[{"op":"search_history","query":"\#(query)"}]}"#,
                                        latest: fixedState(f.state))
        }
        for purpose in [ContextPurpose.lookup, .reply] {
            let plan = try turn.plan(purpose, model: f.model)
            let text = try plan.input.reviewableText()
            #expect(text.contains("Orchard166") && text.contains("Forest294"))
            #expect(!text.contains("Hidden912"))
            try plan.dependencies.validate(f.pin, state: f.state, registry: f.registry)
        }
    }

    @Test func optionalReadFoldAndRestoreKeepTheReceiptAndOriginalAuthority() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let body = "Offline evidence for the unabridged task, section 😀."
        let f = try LookupFixture(root, contents: body)
        var turn = try await search(f)
        let fingerprints = turn.checked.map(\.fingerprint)
        let original = try #require(turn.items.first { $0.source.id == f.first.id })
        let menu = try turn.plan(.lookup, model: f.model)
        #expect(menu.input.applicationInstructions.contains("g1"))
        try turn.manageToolDocument("g1", action: "read", input: menu.input, dependencies: menu.dependencies)
        let read = try turn.plan(.lookup, model: f.model)
        let page = try #require(read.input.blocks.first { $0.citation == "read-g1" })
        #expect(page.kind == .progress && page.text == original.text)
        let note = "Condensed detail"
        try turn.manageToolDocument("g1", action: "compress", summary: note,
                                    input: read.input, dependencies: read.dependencies)
        #expect(turn.isFoldedTool(original.source))
        let reply = try turn.plan(.reply, model: f.model)
        let summary = try #require(reply.input.blocks.first { $0.citation == "fold-g1" })
        #expect(summary.kind == .progress && summary.text == note)
        #expect(!reply.input.applicationInstructions.contains(note))
        #expect(!reply.input.blocks.contains { $0.text == original.text })
        #expect(!reply.trace.sources.contains { $0.location == original.source })
        #expect(reply.trace.restricted)
        #expect(read.dependencies.uses.isSubset(of: reply.dependencies.blocks[summary.citation] ?? []))
        try reply.dependencies.validate(f.pin, state: f.state, registry: f.registry)
        var revoked = f.state
        revoked.bindings?.removeAll { $0.id == f.first.binding }
        #expect(throws: StorageError.self) {
            try reply.dependencies.validate(f.pin, state: revoked, registry: f.registry)
        }
        let saved = try turn.evidence()
        let bytes = try AppJSON.encoder().encode(saved)
        #expect(!String(decoding: bytes, as: UTF8.self).contains(note))
        let folded = try turn.plan(.lookup, model: f.model)
        #expect(folded.input.blocks.contains { $0.citation == "fold-g1" && $0.text == note })
        try turn.manageToolDocument("g1", action: "restore", input: folded.input, dependencies: folded.dependencies)
        let restored = try turn.plan(.reply, model: f.model)
        #expect(restored.input.blocks.contains { $0.kind == .reference && $0.text == original.text })
        #expect(restored.trace.sources.contains { $0.location == original.source })
        #expect(turn.checked.map(\.fingerprint) == fingerprints)
        #expect(f.audit.opened == [f.first.id])
        var reopened = try await f.retry(from: saved, consumed: turn.calls)
        let fresh = try reopened.plan(.reply, model: f.model)
        #expect(!fresh.input.blocks.contains { $0.text == note })
        #expect(fresh.input.blocks.contains { $0.text == original.text })
    }

    @Test func restoringAPagedListKeepsTheExactAuthorizedProjectionWithoutReissuingIt() async throws {
        let fixture = try await OperationFixture()
        defer { fixture.cleanup() }
        let helper = RecordBindingTests()
        let (seed, claim) = try await helper.prepare(fixture, "Read the later Harbor notes.",
            ordinary: true, extraRows: 150, extraColumns: 18)
        var turn = seed
        let store = fixture.service.store
        let live: @Sendable () async -> ServerState = { await store.snapshot() }
        _ = try turn.prepareLookup(model: fixture.model)
        let offer = try #require(turn.offers.first { $0.op == "read_operation" && $0.name.contains("Harbor") })
        let input = #"{"limit":4,"offset":100,"filter":{"hue":"blue"}}"#
        _ = try await turn.evaluate(helper.read(offer.handle, input, column: "note"), latest: live)
        let receipts = turn.checked.map(\.fingerprint)
        let menu = try turn.plan(.lookup, model: fixture.model)
        try #require(try turn.toolDocumentHandles() == ["g1"])
        try turn.manageToolDocument("g1", action: "read", input: menu.input, dependencies: menu.dependencies)
        let read = try turn.plan(.lookup, model: fixture.model)
        let page = try #require(read.input.blocks.first { $0.citation == "read-g1" })
        let rows = try AppJSON.decoder().decode(ComponentJSON.self, from: Data(page.text.utf8))
        #expect(rows["applied"]?["offset"] == .int(100))
        let expected = (103...106).map { ComponentJSON.object(["note": .string("Harbor-\($0)")]) }
        #expect(rows["items"]?.arrayValue == expected)
        let note = "Four matching notes."
        try turn.manageToolDocument("g1", action: "compress", summary: note,
                                    input: read.input, dependencies: read.dependencies)
        let folded = try turn.plan(.reply, model: fixture.model)
        #expect(folded.input.blocks.contains { $0.citation == "fold-g1" && $0.text == note && $0.kind == .progress })
        #expect(!folded.input.blocks.contains { $0.text.contains("Harbor-103") })
        let management = try turn.plan(.lookup, model: fixture.model)
        try turn.manageToolDocument("g1", action: "restore", input: management.input,
                                    dependencies: management.dependencies)
        let reply = try turn.plan(.reply, model: fixture.model)
        #expect(reply.input.blocks.filter { $0.kind == .reference }.map(\.text) == [page.text])
        #expect(!reply.input.blocks.contains { $0.text.contains("Private100") })
        #expect(turn.checked.map(\.fingerprint) == receipts)
        #expect((await live()).agentReceipts(claim.run.id).count == 1)
    }

    @Test func missingPagesInvalidOffsetsAndMandatoryOrReplacedOriginalsCannotBeFolded() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try LookupFixture(root, contents: "Offline café, receipts must stay tied to the original.")
        var turn = try await search(f)
        let menu = try turn.plan(.lookup, model: f.model)
        for (id, offset) in [("g0", 0), ("g2", 0), ("g1", -1), ("g1", Int.max)] {
            #expect(throws: LookupFailure.self) {
                try turn.manageToolDocument(id, action: "read", offset: offset, input: menu.input,
                                            dependencies: menu.dependencies)
            }
        }
        try turn.manageToolDocument("g1", action: "read", input: menu.input, dependencies: menu.dependencies)
        let read = try turn.plan(.lookup, model: f.model)
        let trimmed = read.input.including(read.input.blocks.filter { $0.citation != "read-g1" },
                                          localOnly: read.input.localOnly, removalOrder: [])
        let metered = try read.input.appendingInstructions("Current usage 31.2s")
        #expect(ToolContextDocument.witness(read.input) == ToolContextDocument.witness(metered))
        #expect(ToolContextDocument.witness(read.input) != ToolContextDocument.witness(trimmed))
        #expect(throws: LookupFailure.self) {
            try turn.manageToolDocument("g1", action: "compress", summary: "Lost", input: trimmed,
                                        dependencies: read.dependencies)
        }
        let feedback = ContextBlock(.progress, citation: "untracked", label: "Receipt", text: "Private receipt")
        let combined = read.input.including(read.input.blocks + [feedback], localOnly: true, removalOrder: [])
        #expect(throws: LookupFailure.self) {
            try turn.manageToolDocument("g1", action: "compress", summary: "Mixed", input: combined,
                                        dependencies: read.dependencies)
        }
        for text in ["", "   ", "Bearer fakeSecret012345", String(repeating: "x ", count: 50)] {
            #expect(throws: LookupFailure.self) {
                try turn.manageToolDocument("g1", action: "compress", summary: text, input: read.input,
                                            dependencies: read.dependencies)
            }
        }
        var stale = read.dependencies
        stale.attemptID = UUID()
        #expect(throws: LookupFailure.self) {
            try turn.manageToolDocument("g1", action: "compress", summary: "Stale", input: read.input,
                                        dependencies: stale)
        }
        let index = try #require(turn.items.firstIndex { $0.source.id == f.first.id })
        let item = turn.items[index]
        turn.items[index].required = true
        #expect(try turn.toolDocumentHandles().isEmpty)
        turn.items[index] = .init(kind: item.kind, source: item.source, scope: item.scope,
                                  label: item.label, text: item.text + " changed")
        #expect(throws: LookupFailure.self) {
            try turn.manageToolDocument("g1", action: "compress", summary: "Stale", input: read.input,
                                        dependencies: read.dependencies)
        }
        #expect(!turn.isFoldedTool(item.source))
    }

    @Test(arguments: [false, true])
    func historyLocatorMatchesOnlyTheDeliveredBytesOfTheSameVisibleOriginal(_ partial: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        var f = try LookupFixture(root)
        let body = String(repeating: "A blank row.\n", count: partial ? 480 : 0) + "Orbit487 had 13 seats."
        let message = Message(body, role: .user)
        f.state.app.chats[0].messages.insert(message, at: 0)
        var turn = try await f.session()
        turn.workingDocument = WorkingDocument(f.pin, state: f.state, history: turn.history, device: f.pin.deviceID)
        _ = try turn.plan(.lookup, model: f.model)
        _ = try await turn.evaluate(#"{"requests":[{"op":"search_history","query":"Orbit487"}]}"#,
                                    latest: fixedState(f.state))
        let menu = try turn.plan(.lookup, model: f.model)
        try turn.manageToolDocument("g1", action: "read", input: menu.input, dependencies: menu.dependencies)
        let read = try turn.plan(.lookup, model: f.model)
        let reply = try turn.plan(.reply, model: f.model)
        for plan in [read, reply] {
            let block = try #require(plan.input.blocks.first { $0.citation == "read-g1" || $0.kind == .history })
            #expect(block.text.contains("Orbit487"))
            #expect((block.text.utf8.count < body.utf8.count) == partial)
            let original = try #require(f.state.toolOriginal(for: block, plan: plan, pin: f.pin))
            let bytes = try AppJSON.encoder().encode(original)
            #expect(!String(decoding: bytes, as: UTF8.self).contains("Orbit487"))
            let saved = try AppJSON.decoder().decode(ToolDocumentOriginal.self, from: bytes)
            #expect(saved.completeHistoryID == (partial ? nil : message.id))
            func visible(_ current: Message?) -> ContextDocumentView.Section? {
                f.state.toolOriginalSection(saved, id: "1", pin: f.pin, history: turn.history,
                    visible: current.map { [message.id: $0] } ?? [:])
            }
            let section = try #require(visible(message))
            #expect(section.loaded && section.kind == .history && section.role == .user)
            #expect(section.text == block.text && section.sources.map(\.id) == [message.id])
            #expect(visible(nil) == nil)
            #expect(visible(Message("X" + body.dropFirst(), role: .user, id: message.id)) == nil)
            #expect(visible(Message(body, role: .assistant, id: message.id)) == nil)
        }
    }

    @Test func aFullWindowShowsTheMissingRangeWithoutInventingAnotherRead() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        var f = try LookupFixture(root)
        for n in 1...5 {
            let text = "OfficeBadge\(n) " + String(repeating: "office documents. ", count: 180) + "Dock\(n)"
            f.state.app.chats[0].messages.insert(Message(text, role: .user), at: 0)
        }
        var turn = try await f.session()
        turn.workingDocument = WorkingDocument(f.pin, state: f.state, history: turn.history, device: f.pin.deviceID)
        _ = try turn.plan(.lookup, model: f.model)
        _ = try await turn.evaluate(#"{"requests":[{"op":"search_history","query":"*"}]}"#,
                                    latest: fixedState(f.state))
        for n in 1...5 {
            _ = try turn.plan(.lookup, model: f.model)
            _ = try await turn.evaluate(#"{"requests":[{"op":"read_history","handle":"h\#(n)","offset":0}]}"#,
                                        latest: fixedState(f.state))
        }
        let receipts = turn.checked.map(\.fingerprint)
        try #require(try turn.toolDocumentHandles().count == 5)
        var small = f.model
        small.contextLength = 4096
        let menu = try turn.plan(.lookup, model: small)
        #expect(ContextBudget(model: small, purpose: .lookup).accommodates(menu.input))
        #expect(menu.input.applicationInstructions.contains("g1[0,"))
        #expect(menu.trace.omissions.contains("Earlier tool data omitted for space."))
        #expect(!menu.input.blocks.contains { $0.citation == "read-g1" })
        try turn.manageToolDocument("g1", action: "read", input: menu.input, dependencies: menu.dependencies)
        let read = try turn.plan(.lookup, model: f.model)
        let pages = read.input.blocks.filter { $0.citation.hasPrefix("read-g") }
        #expect(pages.count == 5 && Set(pages.map(\.citation)).count == 5)
        #expect(!read.input.applicationInstructions.contains("Earlier tool data omitted"))
        #expect(turn.checked.map(\.fingerprint) == receipts)
        try read.dependencies.validate(f.pin, state: f.state, registry: f.registry)
    }

    @Test func smallWindowNeedsAPrefixNoteFromEachContiguousPage() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        var f = try LookupFixture(root)
        let message = Message("Orbit487: " + String(repeating: "19 seats. ", count: 550), role: .user)
        f.state.app.chats[0].messages.insert(message, at: 0)
        var turn = try await f.session()
        turn.workingDocument = WorkingDocument(f.pin, state: f.state, history: turn.history, device: f.pin.deviceID)
        _ = try turn.plan(.lookup, model: f.model)
        _ = try await turn.evaluate(#"{"requests":[{"op":"search_history","query":"Orbit487"}]}"#,
                                    latest: fixedState(f.state))
        _ = try turn.plan(.lookup, model: f.model)
        _ = try await turn.evaluate(#"{"requests":[{"op":"read_history","handle":"h1"}]}"#,
                                    latest: fixedState(f.state))
        let target = try #require(turn.items.first { $0.kind == .history })
        let menu = try turn.plan(.lookup, model: f.model)
        try turn.manageToolDocument("g1", action: "read", input: menu.input, dependencies: menu.dependencies)
        var small = f.model
        small.contextLength = 2048
        let budget = ContextBudget(model: small, purpose: .lookup)
        var data = Data()
        let note = "19 seats"
        while data.count < target.text.utf8.count {
            let next = try turn.toolDocumentPage(model: small)
            let plan = try #require(next)
            #expect(plan.dependencies.document?.isolated == false)
            #expect(plan.dependencies.document?.toolPage == true)
            #expect(budget.accommodates(plan.input))
            try plan.dependencies.validate(f.pin, state: f.state, registry: f.registry)
            let page = try #require(plan.input.blocks.first { $0.citation == "read-g1" })
            try #require(!page.text.isEmpty)
            if data.isEmpty {
                try #require(!turn.toolDocument.completePage)
                #expect(!plan.input.blocks.contains { $0.citation == "prefix-read-g1" })
                var jumped = turn
                try jumped.manageToolDocument("g1", action: "read", offset: page.text.utf8.count,
                                             input: plan.input, dependencies: plan.dependencies)
                let last = try jumped.toolDocumentPage(model: f.model)
                let suffix = try #require(last)
                #expect(jumped.toolDocument.completePage)
                #expect(throws: LookupFailure.self) {
                    try jumped.manageToolDocument("g1", action: "compress", summary: note,
                                                 input: suffix.input, dependencies: suffix.dependencies)
                }
            } else {
                #expect(plan.input.blocks.contains { $0.citation == "prefix-read-g1" && $0.text == note })
            }
            data.append(contentsOf: page.text.utf8)
            if turn.toolDocument.completePage {
                let trimmed = plan.input.including(plan.input.blocks.filter { $0.citation != "prefix-read-g1" },
                                                   localOnly: true, removalOrder: [])
                #expect(ToolContextDocument.witness(trimmed) != ToolContextDocument.witness(plan.input))
                #expect(throws: LookupFailure.self) {
                    try turn.manageToolDocument("g1", action: "compress", summary: note,
                                               input: trimmed, dependencies: plan.dependencies)
                }
                try turn.manageToolDocument("g1", action: "compress", summary: note,
                                           input: plan.input, dependencies: plan.dependencies)
            } else {
                #expect(throws: LookupFailure.self) {
                    try turn.manageToolDocument("g1", action: "read", offset: data.count + 1, summary: note,
                                               input: plan.input, dependencies: plan.dependencies)
                }
                try turn.manageToolDocument("g1", action: "read", offset: data.count, summary: note,
                                           input: plan.input, dependencies: plan.dependencies)
            }
        }
        #expect(data == Data(target.text.utf8))
        #expect(turn.isFoldedTool(target.source))
    }

    @Test func optionalMemoryRemainsSubjectToRevocation() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        var note = ContextNote(scope: .global, value: "Offline reading in the archive room.")
        note.expires = Date.now.addingTimeInterval(3_600)
        var f = try LookupFixture(root, note: note)
        var turn = try await search(f, memory: true)
        let menu = try turn.plan(.lookup, model: f.model)
        try turn.manageToolDocument("g1", action: "read", input: menu.input, dependencies: menu.dependencies)
        let read = try turn.plan(.lookup, model: f.model)
        let page = try #require(read.input.blocks.first { $0.citation == "read-g1" })
        let stamp = try #require(f.state.toolOriginal(for: page, plan: read, pin: f.pin))
        let archive = try AppJSON.encoder().encode(stamp)
        #expect(!String(decoding: archive, as: UTF8.self).contains("archive room"))
        let saved = try AppJSON.decoder().decode(ToolDocumentOriginal.self, from: archive)
        let loaded = try #require(f.state.toolOriginalSection(saved, id: "3", pin: f.pin,
                                                             history: turn.history, visible: [:]))
        #expect(loaded.text == note.value && loaded.kind == .memory && loaded.loaded && !loaded.summarized)
        #expect(loaded.expires == note.expires && saved.completeHistoryID == nil)
        var disabled = f.state
        disabled.disabledMemory = [.global]
        #expect(disabled.toolOriginalSection(saved, id: "3", pin: f.pin, history: turn.history, visible: [:]) == nil)
        try turn.manageToolDocument("g1", action: "compress", summary: "Reading",
                                    input: read.input, dependencies: read.dependencies)
        let reply = try turn.plan(.reply, model: f.model)
        #expect(reply.input.blocks.contains { $0.citation == "fold-g1" && $0.text == "Reading" })
        let fold = try #require(reply.input.blocks.first { $0.citation == "fold-g1" })
        #expect(f.state.toolOriginal(for: fold, plan: reply, pin: f.pin) == nil)
        try reply.dependencies.validate(f.pin, state: f.state, registry: f.registry)
        try f.state.editMemory(.init(f.state.memorySettings.revision, .forget(note.id)), device: f.pin.deviceID)
        #expect(f.state.toolOriginalSection(saved, id: "3", pin: f.pin, history: turn.history, visible: [:]) == nil)
        #expect(throws: StorageError.self) {
            try reply.dependencies.validate(f.pin, state: f.state, registry: f.registry)
        }
    }

    @Test func otherVisibleMaterialIsNotLostAtCompression() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try LookupFixture(root)
        var turn = try await search(f)
        let menu = try turn.plan(.lookup, model: f.model)
        try turn.manageToolDocument("g1", action: "read", input: menu.input, dependencies: menu.dependencies)
        let read = try turn.plan(.lookup, model: f.model)
        var dependencies = read.dependencies
        let other = SourceUse.note(UUID(), 2)
        dependencies.blocks["other"] = [other]
        let direct = WorkingDocument.Fragment(
            source: .init(user: UUID(), reply: UUID(), revision: 1, stamp: "direct"), bytes: 7)
        let inherited = WorkingDocument.Fragment(
            source: .init(user: UUID(), reply: UUID(), revision: 1, stamp: "inherited"), bytes: 9)
        dependencies.document?.fragments["t"] = direct
        dependencies.toolDocumentSources["other"] = [inherited]
        try turn.manageToolDocument("g1", action: "compress", summary: "Short",
                                    input: read.input, dependencies: dependencies)
        let reply = try turn.plan(.reply, model: f.model)
        #expect(reply.dependencies.blocks["fold-g1"]?.contains(other) == true)
        let sources = try #require(reply.dependencies.toolDocumentSources["fold-g1"])
        #expect(sources.contains(direct) && sources.contains(inherited))
        #expect(throws: StorageError.self) {
            try reply.dependencies.validate(f.pin, state: f.state, registry: f.registry)
        }
    }

    @Test func joinedWorkspacePagesRequireAllMatchingReceiptsIncludingOffsets() {
        let source = SourceLocation(UUID(), version: 4, position: "example")
        let item = ContextItem(kind: .reference, source: source, scope: .global,
                               label: "not a byte selector", text: "abc中\n[…]\n末")
        func proof(_ offset: Int, _ text: String) -> VerifiedEvidence.Read {
            .init(operation: .read_workspace, target: source, fingerprint: "p\(offset)", outcome: .partial,
                  points: [.init(source, text)], workspaceStart: offset)
        }
        let spans = [10..<13, 0..<3, 3..<6]
        let reads = [proof(0, "abc"), proof(3, "中"), proof(10, "末")]
        #expect(ToolContextDocument.workspaceReceipts(item, spans: spans, reads: reads) == ["p0", "p3", "p10"])
        for substitute in [proof(7, "末"), proof(10, "尾"), proof(10, "末x")] {
            let partial = Array(reads.dropLast()) + [substitute]
            #expect(ToolContextDocument.workspaceReceipts(item, spans: spans, reads: partial) == nil)
        }
        #expect(ToolContextDocument.workspaceReceipts(item, spans: [0..<3, 3..<6], reads: reads) == nil)
    }

    @Test func pageUsesUtf8ByteOffsetsAndBudgetWithoutLoss() throws {
        let text = "中🌧e\u{301}/文字"
        var result = Data()
        while result.count < text.utf8.count {
            let page = try ToolContextDocument.page(in: text, from: result.count) { _, value in value.utf8.count <= 4 }
            let span = try #require(page)
            #expect(span.lowerBound == result.count && span.count > 0 && span.count <= 4)
            result.append(contentsOf: try TurnReadingPages.bytes(text, in: span).utf8)
        }
        #expect(result == Data(text.utf8))
        let none = try ToolContextDocument.page(in: text, from: 0) { _, _ in false }
        #expect(none == nil)
        #expect(throws: LookupFailure.self) {
            _ = try ToolContextDocument.page(in: text, from: 1) { _, _ in true }
        }
    }
}
