#if DEBUG
import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Foundation
import Synchronization
import Testing
import Vapor

/// No listener, user profile or model service. The receiver runs *after*
/// dispatch authorization. Neither a frame nor a call row is seeded here.
struct ChatContextDocumentHTTPTests {
    private static let longText = "Atlas\n  let s = \"e\u{301}\"\n\n" + String(repeating: "东桥🌉", count: 1_700) + " 到站"

    private struct Turn {
        let chat: UUID
        let task: UUID
        let origin: UUID
        let reply: UUID
        let input: ModelContext
        let plans: [ModelContext]

        var retired: String { "/api/v1/threads/\(chat)/context-document?task=\(task)" }
    }

    private struct Session {
        let app: Application
        let service: AidesService
        let author: PairingResult
        let peer: PairingResult
        let model: ModelProfile
        let other: ModelProfile
        let chat: UUID
        let adjacent: UUID

        init(_ app: Application, _ service: AidesService) async throws {
            self.app = app
            self.service = service
            author = try await service.pair(code: service.host.createInvite(), name: "Studio")
            peer = try await service.pair(code: service.host.createInvite(), name: "Studio")
            let models = (0..<2).map { _ in
                ModelProfile(name: "Synthetic", kind: .mock, endpoint: "", model: "context-fixture", contextLength: 32_768)
            }
            let chats = (0..<2).map { _ in Chat(title: "Notes", role: .task) }
            model = models[0]
            other = models[1]
            chat = chats[0].id
            adjacent = chats[1].id
            try await service.store.update { state in
                state.app.models = models
                state.app.chats = chats
                state.revise()
            }
        }

        func claim(_ text: String, from client: PairingResult, in thread: UUID,
                   legacySingle: Bool = false) async throws -> ClaimedReply {
            let snapshot = await service.store.snapshot()
            let route = try #require(ChatModelRoute(model, in: snapshot.app))
            var input = NewMessage(text: text, modelID: model.id, approveCloud: false, cloudPreferenceRevision: nil,
                computerObservation: nil, attachments: nil, toolkitResourceID: nil, toolkitMailAccountID: nil,
                expectedRoute: route, requestID: UUID())
            if legacySingle {
                var limit = TurnSelection(revision: try #require(snapshot.contextRevision))
                limit.modelID = model.id
                limit.preferenceRevision = snapshot.app.settings.preferenceRevision
                limit.messageOnly = true
                input.selection = limit
                input.inputPolicyVersion = nil
            }
            let endpoint = legacySingle ? "message-only" : "messages"
            let body = legacySingle ? try AppJSON.encoder().encode(input) :
                try AppJSON.encoder().encode(["explicitInput": input])
            let response = try await WorkspaceSessionTests.send(app, .POST, "/api/v1/threads/\(thread)/\(endpoint)",
                token: client.token, body: body)
            try #require(response.status == .ok)
            let claim = try #require(try await service.store.claimQueuedReply())
            try #require(claim.chatID == thread)
            // Only completed, visible pairs can appear in the public view.
            if !legacySingle {
                let pending = try await read(path(thread), client)
                #expect(!pending.sections.contains { $0.text == text })
            }
            return claim
        }

        func send(_ text: String, answer: String, from client: PairingResult, in thread: UUID,
                  legacySingle: Bool = false, firstProposal: String? = nil) async throws -> Turn {
            let claim = try await claim(text, from: client, in: thread, legacySingle: legacySingle)
            let transport = ModelClient(exchange: { _ in throw ModelExecutionError.unavailable },
                                        exchangeLines: { _, _ in throw ModelExecutionError.unavailable })
            let gateway = ModelGateway(host: service.host, store: service.store, chatGPT: service.chatGPT,
                                       localModels: service.localModels, client: transport)
            let runtime = AgentRuntime(claim, gateway: gateway, notifications: ReplyNotifications(),
                registry: .init(workspace: service.host.directory), useLoop: true)
            let frames = Mutex<[ModelContext]>([])
            let result = await ModelClient.$stubReceiver.withValue({ request in
                let index = frames.withLock { $0.append(request.context); return $0.count }
                let planning = Flagship.Frame.isLookup(request.context.applicationInstructions)
                let direct = #"{"action":"answer"}"#
                let choice = index == 1 ? firstProposal ?? direct : direct
                return ModelOutput(text: planning ? choice : answer, inputTokens: 20, outputTokens: 3)
            }) { await runtime.run() }
            try #require(result == .completed)
            let received = frames.withLock { $0 }
            let final = try #require(received.last)
            try #require(final.currentMessage.text == text && final.currentMessage.sourceMessageID == claim.origin)
            let end = await service.store.snapshot()
            let calls = end.context.calls.filter { $0.value.taskID == claim.run.id && $0.value.dispatchedAt != nil }
            try #require(calls.count == received.count)
            let replies = calls.filter { $0.value.purpose == .reply && $0.value.receivedAt != nil }
            try #require(replies.count == 1)
            return Turn(chat: thread, task: claim.run.id, origin: claim.origin, reply: try #require(replies.keys.first),
                        input: final, plans: Array(received.dropLast()))
        }

        /// An old client cannot change any state, even by combining a retired
        /// edit with a valid mutation at the current revision.
        func rejectRetiredEdits(_ turn: Turn) async throws {
            let before = await service.store.snapshot()
            for extra in [false, true] {
                var fields: [String: Any] = ["exclude": ["_0": turn.origin.uuidString, "_1": true] as [String: Any]]
                if extra {
                    let legitimate = MemoryEdit(before.memorySettings.revision, .automatic(.chat(turn.chat), false))
                    let encoded = try AppJSON.encoder().encode(legitimate)
                    let request = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
                    let change = try #require(request["change"] as? [String: Any])
                    let current = try #require(change["automatic"] as? [String: Any])
                    fields["automatic"] = current
                }
                let payload: [String: Any] = ["revision": before.memorySettings.revision, "change": fields]
                let response = try await WorkspaceSessionTests.send(app, .POST, "/api/v1/context/memory",
                    token: peer.token, body: JSONSerialization.data(withJSONObject: payload))
                #expect(response.status == .badRequest)
                let after = await service.store.snapshot()
                #expect(after.app.revision == before.app.revision)
                #expect(after.contextRevision == before.contextRevision)
                #expect(after.disabledMemory == before.disabledMemory)
                #expect(after.automaticEpochs == before.automaticEpochs)
            }
        }

        func path(_ thread: UUID, revision: UUID? = nil, page: Int = 0) -> String {
            let base = "/api/v1/threads/\(thread)/current-context?model=\(model.id)"
            return revision.map { base + "&revision=\($0)&page=\(page)" } ?? base
        }

        func read(_ path: String, _ client: PairingResult) async throws -> ChatCurrentContext {
            let response = try await WorkspaceSessionTests.send(app, .GET, path, token: client.token)
            try #require(response.status == .ok)
            #expect(response.headers.first(name: .cacheControl) == "no-store")
            let data = try #require(response.body.data)
            let body = String(decoding: data, as: UTF8.self)
            for key in ["documentFrame", "applicationInstructions", "digest", "sources", "locator", "attemptID"] {
                #expect(!body.contains("\"\(key)\":"))
            }
            let root = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
            var keys: Set<String> = ["format", "workspaceID", "chatID", "revision", "page", "pageCount", "sections"]
            if !path.contains("model=none") { keys.insert("modelID") }
            #expect(Set(root.keys) == keys)
            let sections = try #require(root["sections"] as? [[String: Any]])
            #expect(sections.allSatisfy { Set($0.keys).isSubset(of: ["role", "text", "continued"]) })
            return try AppJSON.decoder().decode(ChatCurrentContext.self, from: data)
        }

        func document(_ client: PairingResult) async throws -> [ChatCurrentContext.Section] {
            let first = try await read(path(chat), client)
            var parts = [first]
            for index in 1..<first.pageCount {
                parts.append(try await read(path(chat, revision: first.revision, page: index), client))
            }
            return try ChatCurrentContext.joined(parts)
        }

        func reject(_ path: String, _ client: PairingResult, _ status: HTTPStatus) async throws {
            let response = try await WorkspaceSessionTests.send(app, .GET, path, token: client.token)
            #expect(response.status == status, "\(path)")
            let text = String(decoding: response.body.data ?? Data(), as: UTF8.self)
            #expect(!text.contains("Atlas") && !text.contains("\"sections\""))
        }
    }

    @Test func linkedNotesAreEditableButCannotBeCreatedOrRelinked() async throws {
        try await WorkspaceSessionTests.isolated { app, service in
            let s = try await Session(app, service)
            let first = try await s.send("Atlas blue notebook", answer: "Noted.", from: s.author, in: s.chat)
            let scope = ContextScope.chat(s.chat)
            let old = ContextNote(scope: scope, value: "Original", source: first.origin)
            try await service.store.update { state in
                try state.loadLegacyLinkedNote(old)
                state.revise()
            }
            let before = await service.store.snapshot()
            let document = try await s.document(s.author)

            func send(_ change: MemoryChange, _ status: HTTPStatus) async throws {
                let previous = await service.store.snapshot()
                let edit = MemoryEdit(previous.memorySettings.revision, change)
                let response = try await WorkspaceSessionTests.send(app, .POST, "/api/v1/context/memory",
                    token: s.peer.token, body: AppJSON.encoder().encode(edit))
                try #require(response.status == status)
                if status != .ok {
                    let after = await service.store.snapshot()
                    #expect(after.app.revision == previous.app.revision)
                    #expect(after.contextRevision == previous.contextRevision)
                    #expect(after.context.forgotten == previous.context.forgotten)
                    #expect(after.memorySettings.notes.map(\.id) == previous.memorySettings.notes.map(\.id))
                    for item in previous.memorySettings.notes {
                        let same = try #require(after.context.notes[item.id])
                        #expect(same.version == item.version && same.revision == item.revision)
                        #expect(same.source == item.source && same.value == item.value)
                        #expect(same.status == item.status && same.eligible == item.eligible)
                    }
                }
            }

            for source in [first.origin, first.task, UUID()] {
                for value in ["Atlas blue notebook", "blue"] {
                    try await send(.save(ContextNote(scope: scope, value: value, source: source)), .forbidden)
                }
            }
            var legacy = try #require(before.context.notes[old.id])
            var copy = legacy
            copy.id = UUID()
            try await send(.save(copy), .forbidden)
            copy.version = 0
            try await send(.save(copy), .forbidden)
            for link in [nil, first.task] {
                var changed = legacy
                changed.source = link
                try await send(.save(changed), .forbidden)
            }

            let fresh = ContextNote(scope: scope, value: "Independent")
            try await send(.save(fresh), .ok)
            let saved = await service.store.snapshot()
            var independent = try #require(saved.context.notes[fresh.id])
            independent.source = first.origin
            try await send(.save(independent), .forbidden)
            independent.source = nil
            independent.value = "Revised"
            try await send(.save(independent), .ok)
            legacy.value = "Updated"
            legacy.eligible = true
            try await send(.save(legacy), .ok)
            let changed = await service.store.snapshot()
            let linked = try #require(changed.context.notes[old.id])
            #expect(linked.source == first.origin && linked.version == 2 && !linked.eligible)
            #expect(linked.value == "Updated")
            try await send(.forget(old.id), .ok)
            try await send(.save(legacy), .forbidden)
            let after = await service.store.snapshot()
            #expect(after.context.notes[old.id] == nil)
            #expect(after.context.notes[fresh.id]?.value == "Revised")
            #expect(after.app.metrics.requests == before.app.metrics.requests)
            #expect(Set(after.context.calls.keys) == Set(before.context.calls.keys))
            #expect(try await s.document(s.peer) == document)
        }
    }

    @Test func currentDocumentIncludesTheLatestCompletedPairForBothReaders() async throws {
        try await WorkspaceSessionTests.isolated { app, service in
            let s = try await Session(app, service)
            let first = try await s.send("Atlas 茶点安排", answer: "下午。", from: s.author, in: s.chat)
            let initial = try await s.read(s.path(s.chat), s.peer)
            #expect(try ChatCurrentContext.joined([initial]).map(\.text) == ["Atlas 茶点安排", "下午。"])
            let next = try await s.send("Atlas 本轮文字", answer: "下午。", from: s.peer, in: s.chat)
            let state = await service.store.snapshot()
            try #require(next.input.history.compactMap(\.sourceMessageID) == [first.origin, first.task])
            try await s.reject(s.path(s.chat, revision: initial.revision), s.peer, .conflict)
            let left = try await s.read(s.path(s.chat), s.author)
            let right = try await s.read(s.path(s.chat), s.peer)
            #expect(left.revision != right.revision)
            for page in [left, right] {
                #expect(page.format == ChatCurrentContext.version && page.workspaceID == state.workspaceID)
                #expect(page.chatID == s.chat && page.modelID == s.model.id)
                let contents = try ChatCurrentContext.joined([page])
                #expect(contents.map(\.role) == [.user, .assistant, .user, .assistant])
                #expect(contents.map(\.text) == ["Atlas 茶点安排", "下午。", "Atlas 本轮文字", "下午。"])
            }
            // The diagnostic still ends at the input of that call. It
            // cannot supply the newly committed answer for the viewer.
            for turn in [first, next] {
                let query = FrameInspectionQuery(task: turn.task, call: turn.reply)
                let inspected = try await service.inspectFrame(in: s.chat, client: s.peer, query: query)
                let other = try await service.inspectFrame(in: s.chat, client: s.author, query: query)
                #expect(inspected.revision != other.revision && inspected.sections == other.sections)
                let kept = inspected.sections.filter { $0.state == .retained }
                let user = try #require(kept.first { $0.kind == .input })
                #expect(user.role == .user && user.messageID == turn.origin && user.text == turn.input.currentMessage.text)
                #expect(kept.filter { $0.kind == .history }.compactMap(\.text) == turn.input.history.map(\.text))
                #expect(!kept.contains { $0.messageID == turn.task })
                try await s.reject(turn.retired, s.peer, .notFound)
                try await s.reject(turn.retired + "&call=\(turn.reply)", s.author, .notFound)
            }
            let after = await service.store.snapshot()
            #expect(after.app.revision == state.app.revision && after.app.metrics.requests == state.app.metrics.requests)
            #expect(Set(after.context.calls.keys) == Set(state.context.calls.keys))
            try await s.rejectRetiredEdits(first)
            let unchanged = try await s.read(s.path(s.chat, revision: right.revision), s.peer)
            #expect(unchanged.revision == right.revision && unchanged.sections == right.sections)
        }
    }

    @Test func longMessagesUseOneRevisionAndSurviveScalarBoundaries() async throws {
        try await WorkspaceSessionTests.isolated { app, service in
            let s = try await Session(app, service)
            let text = Self.longText
            // Exercise the former single-message route independently of ordinary turns.
            var expected = [String]()
            for index in 1...16 {
                let question = "Atlas \(index):\n" + text
                let answer = "Stop \(index)."
                _ = try await s.send(question, answer: answer, from: s.author, in: s.chat, legacySingle: true)
                expected.append(contentsOf: [question, answer])
            }
            let turn = try await s.send(text, answer: "Arrived.", from: s.author, in: s.chat, legacySingle: true)
            expected.append(contentsOf: [text, "Arrived."])
            let clock = ContinuousClock()
            let start = clock.now
            let first = try await s.read(s.path(s.chat), s.peer)
            try #require(first.pageCount > 1)
            let cursor = s.path(s.chat, revision: first.revision, page: 1)
            var parts = [first]
            for index in 1..<first.pageCount {
                parts.append(try await s.read(s.path(s.chat, revision: first.revision, page: index), s.peer))
            }
            let joined = try ChatCurrentContext.joined(parts)
            let elapsed = start.duration(to: clock.now)
            let bytes = expected.reduce(0) { $0 + $1.utf8.count }
            print("current-context HTTP \(bytes) bytes, \(parts.count) GETs in \(elapsed)")
            try #require(joined.count == expected.count)
            for (section, original) in zip(joined, expected) {
                #expect(section.text.utf8.elementsEqual(original.utf8))
            }
            try await s.reject(cursor, s.author, .conflict)
            try await s.reject(s.path(s.chat, revision: first.revision, page: parts.count), s.peer, .conflict)
            try await s.rejectRetiredEdits(turn)
            let samePage = try await s.read(cursor, s.peer)
            #expect(samePage.sections == parts[1].sections)
            _ = try await s.send("One more stop.", answer: "New stop.", from: s.author, in: s.chat, legacySingle: true)
            try await s.reject(cursor, s.peer, .conflict)
            let updated = try await s.document(s.peer)
            #expect(updated.count == expected.count + 2 && updated.last?.text == "New stop.")

            let legacy = try await s.send("Atlas single", answer: "Single.", from: s.peer, in: s.adjacent, legacySingle: true)
            let state = await service.store.snapshot()
            #expect(state.context.requests[legacy.task]?.selection?.messageOnly == true)
            #expect(state.context.calls[legacy.reply]?.documentFrame == nil)
            try await s.reject(legacy.retired, s.author, .notFound)
            try await s.reject(legacy.retired + "&call=\(legacy.reply)", s.author, .notFound)
            // A message-only turn has no browsable call frame. Its own
            // ordinary saved pair follows the same replay rule as the next turn.
            let saved = try await s.read(s.path(s.adjacent), s.peer)
            let control = try await s.send("Next ordinary request", answer: "Done.", from: s.author, in: s.adjacent)
            #expect(legacy.input.history.isEmpty)
            #expect(control.input.history.compactMap(\.sourceMessageID) == [legacy.origin, legacy.task])
            #expect(saved.sections.map(\.text) == control.input.history.map(\.text))
        }
    }

    @Test func longOrdinaryChatMatchesTheFullLiveDocumentBeforeFitting() async throws {
        try await WorkspaceSessionTests.isolated { app, service in
            let s = try await Session(app, service)
            var turns = [Turn]()
            for index in 1...17 {
                let question = index == 17 ? Self.longText : "Atlas \(index):\n" + Self.longText
                let answer = index == 17 ? "Arrived." : "Stop \(index)."
                turns.append(try await s.send(question, answer: answer, from: s.author, in: s.chat))
            }
            let state = await service.store.snapshot()
            let sixth = turns[5]
            #expect(turns.contains { !$0.plans.isEmpty })
            let current = try await s.document(s.peer)
            #expect(try await s.document(s.author) == current)
            // Inspect the full authorization index of an ordinary request,
            // before fitting its window and without dispatching it.
            let check = try await s.claim("Review the current conversation.", from: s.peer, in: s.chat)
            let snapshot = await service.store.snapshot()
            let pin = try #require(snapshot.context.requests[check.run.id])
            let book = try snapshot.liveDocument(pin)
            #expect(book.pairs.map(\.user.id) == turns.map(\.origin))
            #expect(book.pairs.map(\.reply.id) == turns.map(\.task))
            let saved = book.pairs.flatMap { [$0.user, $0.reply] }
            try #require(current.count == saved.count)
            for (section, message) in zip(current, saved) {
                #expect(section.role == message.role)
                #expect(section.text.utf8.elementsEqual(message.text.utf8))
            }
            #expect(snapshot.context.calls.count == state.context.calls.count)
            print("current-context ordinary turns \(turns.count), eligible \(book.pairs.count), sections \(current.count)")
            try Self.verifyOldData(snapshot, turns: turns, session: s, pin: pin)
            try await s.rejectRetiredEdits(sixth)
            for device in [s.author, s.peer] {
                let refreshed = try await s.document(device)
                #expect(refreshed == current)
            }
        }
    }

    private static func verifyOldData(_ state: ServerState, turns: [Turn], session: Session, pin: ContextRequest) throws {
        let expected = try state.currentChatDocument(chatID: session.chat, device: session.peer.deviceID).entries.map(\.text)
        var old = state
        for flag in [false, true] {
            for turn in turns { old.context.traces[turn.task]?.restricted = flag }
            let viewer = try old.currentChatDocument(chatID: session.chat, device: session.peer.deviceID)
            #expect(viewer.entries.map(\.text) == expected)
            #expect(try old.liveDocument(pin).pairs.map(\.reply.id) == turns.map(\.task))
        }
        old.context.calls = [:]
        for turn in turns {
            old.context.traces[turn.task] = nil
            old.context.requests[turn.task] = nil
        }
        old.runs.removeAll { $0.id != pin.taskID }
        let stripped = try old.currentChatDocument(chatID: session.chat, device: session.author.deviceID)
        #expect(stripped.entries.map(\.text) == expected)
        #expect(try old.liveDocument(pin).pairs.map(\.reply.id) == turns.map(\.task))
    }

    @Test func savedTurnsSurviveEmptyLookupsHitsAndInvalidProposals() async throws {
        try await WorkspaceSessionTests.isolated { app, service in
            let s = try await Session(app, service)
            for index in 1...5 {
                let question = "Waypoint\(index)\n" + Self.longText
                _ = try await s.send(question, answer: "Stop \(index).", from: s.author, in: s.chat)
            }
            let probes = [
                (#"{"requests":[{"op":"search_history","query":"NoSuchPier"}]}"#, "0 matches on this page"),
                (#"{"requests":[{"op":"search_history","query":"*"}]}"#, "matches on this page"),
                (#"{"requests":[{"op":"search_history","query":"Waypoint1"}]}"#, "Waypoint1"),
                (#"{"requests":[{"op":"read_history","handle":"not-issued"}]}"#, ""),
                (#"{"action":"answer","unexpected":true}"#, "")
            ]
            var tested = [Turn]()
            for (i, probe) in probes.enumerated() {
                let turn = try await s.send("Attempt \(i).", answer: "Reply \(i).", from: s.peer,
                                            in: s.chat, firstProposal: probe.0)
                tested.append(turn)
                let plan = try #require(turn.plans.first)
                #expect(plan.blocks.contains { $0.text.contains("search_history(") })
                if !probe.1.isEmpty {
                    let followUp = try #require(turn.plans.dropFirst().first)
                    #expect(followUp.blocks.contains { $0.text.contains(probe.1) })
                }
            }
            let shown = try await s.document(s.author)
            let check = try await s.claim("Next ordinary message.", from: s.author, in: s.chat)
            let state = await service.store.snapshot()
            let pin = try #require(state.context.requests[check.run.id])
            let book = try state.liveDocument(pin)
            for turn in tested {
                #expect(book.pairs.contains { $0.reply.id == turn.task })
                #expect(shown.contains { $0.text == turn.input.currentMessage.text })
            }
        }
    }

    @Test func noBorrowedRevisionsOrFormerSelectorsAndNoReadAfterUnpairing() async throws {
        try await WorkspaceSessionTests.isolated { app, service in
            let s = try await Session(app, service)
            let a = try await s.send("Atlas North", answer: "North", from: s.author, in: s.chat)
            _ = try await s.send("Atlas South", answer: "South", from: s.peer, in: s.adjacent)
            let state = await service.store.snapshot()
            let path = s.path(s.chat)
            let page = try await s.read(path, s.peer)
            let cursor = s.path(s.chat, revision: page.revision)
            #expect(try await s.read(cursor, s.peer) == page)
            for extra in ["&task=\(a.task)", "&call=\(a.reply)", "&originals=0", "&page=0", "&revision=\(page.revision)",
                          "&model=\(s.model.id)", "&device=\(s.author.deviceID)", "&revision=\(page.revision)&page=01"] {
                try await s.reject(path + extra, s.peer, .badRequest)
            }
            try await s.reject(s.path(s.adjacent, revision: page.revision), s.peer, .conflict)
            try await s.reject(cursor, s.author, .conflict)
            try await s.reject(s.path(UUID()), s.author, .notFound)
            let missing = Request(application: app, method: .GET, url: URI(string: path), on: app.eventLoopGroup.next())
            let unauthorized = try await app.responder.current.respond(to: missing).get()
            #expect(unauthorized.status == .unauthorized)
            _ = try await service.revoke(s.peer.deviceID, deviceID: s.author.deviceID)
            try await s.reject(cursor, s.peer, .unauthorized)
            let live = try await s.read(path, s.author)
            #expect(live.sections == page.sections)
            let after = await service.store.snapshot()
            #expect(Set(after.context.calls.keys) == Set(state.context.calls.keys))
            #expect(after.app.metrics.requests == state.app.metrics.requests)
        }
    }

    @Test func currentBindingDoesNotRequireAnInstalledOrSelectedModel() async throws {
        try await WorkspaceSessionTests.isolated { app, service in
            let s = try await Session(app, service)
            _ = try await s.send("Atlas 轻舟", answer: "轻舟", from: s.author, in: s.chat)
            let page = try await s.read(s.path(s.chat), s.peer)
            let state = await service.store.snapshot()
            let route = try #require(ChatModelRoute(s.other, in: state.app))
            _ = try await service.selectChatModel(s.other.id, in: s.chat, deviceID: s.peer.deviceID,
                                                  expecting: route, previous: s.model.id)
            try await s.reject(s.path(s.chat, revision: page.revision), s.peer, .conflict)
            try await s.reject(s.path(s.chat), s.author, .conflict)
            let path = "/api/v1/threads/\(s.chat)/current-context?model="
            let switched = try await s.read(path + s.other.id.uuidString, s.author)
            #expect(switched.sections == page.sections)
            try await s.reject(path + "none", s.peer, .conflict)
            try await service.store.update { state in
                state.app.models = []
                state.revise()
            }
            #expect(try await s.read(path + s.other.id.uuidString, s.peer).sections == page.sections)
            try await service.store.update { state in
                let index = try #require(state.app.chats.firstIndex { $0.id == s.chat })
                state.app.chats[index].modelID = nil
                state.revise()
            }
            try await s.reject(path + s.other.id.uuidString, s.author, .conflict)
            for client in [s.peer, s.author] {
                let unbound = try await s.read(path + "none", client)
                #expect(unbound.modelID == nil && unbound.sections == page.sections)
            }
            let reopened = try await AidesService(host: service.host)
            let fresh = try await Application.make(.testing)
            do {
                configureRoutes(fresh, service: reopened)
                let result = try await WorkspaceSessionTests.send(fresh, .GET, path + "none", token: s.peer.token)
                try #require(result.status == .ok)
                let data = try #require(result.body.data)
                let document = try AppJSON.decoder().decode(ChatCurrentContext.self, from: data)
                #expect(document.modelID == nil && document.sections == page.sections)
                let after = await reopened.store.snapshot()
                #expect(after.app.metrics.requests == state.app.metrics.requests)
            } catch {
                try? await fresh.asyncShutdown()
                throw error
            }
            try await fresh.asyncShutdown()
            try await service.store.update { state in
                let index = try #require(state.app.chats.firstIndex { $0.id == s.chat })
                state.app.chats[index].archivedAt = .now
                state.revise()
            }
            try await s.reject(path + "none", s.author, .forbidden)
        }
    }
}
#endif
