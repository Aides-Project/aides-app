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
    private struct Turn {
        let chat: UUID
        let task: UUID
        let origin: UUID
        let reply: UUID
        let input: ModelContext

        var endpoint: String { "/api/v1/threads/\(chat)/context-document" }
        var path: String { "\(endpoint)?task=\(task)" }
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

        func send(_ text: String, answer: String, from client: PairingResult, in thread: UUID,
                  legacySingle: Bool = false) async throws -> Turn {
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
            // Admitted, but no actual call yet. The question must not be used to invent a document.
            try await reject("/api/v1/threads/\(thread)/context-document?task=\(claim.run.id)", client, .notFound)
            let transport = ModelClient(exchange: { _ in throw ModelExecutionError.unavailable },
                                        exchangeLines: { _, _ in throw ModelExecutionError.unavailable })
            let gateway = ModelGateway(host: service.host, store: service.store, chatGPT: service.chatGPT,
                                       localModels: service.localModels, client: transport)
            let runtime = AgentRuntime(claim, gateway: gateway, notifications: ReplyNotifications(),
                registry: .init(workspace: service.host.directory), useLoop: true)
            let frames = Mutex<[ModelContext]>([])
            let result = await ModelClient.$stubReceiver.withValue({ request in
                frames.withLock { $0.append(request.context) }
                let planning = request.context.applicationInstructions.contains(#"{"action":"answer"}"#)
                return ModelOutput(text: planning ? #"{"action":"answer"}"# : answer, inputTokens: 20, outputTokens: 3)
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
            return Turn(chat: thread, task: claim.run.id, origin: claim.origin, reply: try #require(replies.keys.first), input: final)
        }

        func exclude(_ turn: Turn) async throws {
            let state = await service.store.snapshot()
            let edit = MemoryEdit(state.memorySettings.revision, .exclude(turn.origin, true))
            let changed = try await WorkspaceSessionTests.send(app, .POST, "/api/v1/context/memory",
                token: peer.token, body: AppJSON.encoder().encode(edit))
            try #require(changed.status == .ok)
        }

        func read(_ path: String, _ client: PairingResult) async throws -> ChatContextDocument {
            let response = try await WorkspaceSessionTests.send(app, .GET, path, token: client.token)
            try #require(response.status == .ok)
            #expect(response.headers.first(name: .cacheControl) == "no-store")
            let data = try #require(response.body.data)
            let body = String(decoding: data, as: UTF8.self)
            for key in ["documentFrame", "applicationInstructions", "digest", "sources", "locator", "attemptID"] {
                #expect(!body.contains("\"\(key)\":"))
            }
            return try AppJSON.decoder().decode(ChatContextDocument.self, from: data)
        }

        func reject(_ path: String, _ client: PairingResult, _ status: HTTPStatus) async throws {
            let response = try await WorkspaceSessionTests.send(app, .GET, path, token: client.token)
            #expect(response.status == status, "\(path)")
            let text = String(decoding: response.body.data ?? Data(), as: UTF8.self)
            #expect(!text.contains("Atlas") && !text.contains("\"sections\""))
        }
    }

    @Test func documentsMatchDispatchedFramesForBothSendersAndBothReaders() async throws {
        try await WorkspaceSessionTests.isolated { app, service in
            let s = try await Session(app, service)
            let first = try await s.send("Atlas 茶点安排", answer: "Atlas 茶点安排在下午。", from: s.author, in: s.chat)
            let next = try await s.send("Atlas 本轮文字", answer: "Atlas 目前的回复。", from: s.peer, in: s.chat)
            let state = await service.store.snapshot()
            try #require(next.input.history.compactMap(\.sourceMessageID) == [first.origin, first.task])
            for turn in [first, next] {
                let left = try await s.read(turn.path, s.author)
                let right = try await s.read(turn.path, s.peer)
                #expect(left.format == ChatContextDocument.version && left.workspaceID == state.workspaceID)
                #expect(left.chatID == s.chat && left.taskID == turn.task && left.originID == turn.origin)
                #expect(left.modelID == s.model.id && left.callID == turn.reply && right.callID == turn.reply)
                #expect(left.page == 0 && left.pageCount == 1 && left.later == nil && left.originals == nil)
                #expect(left.sections == right.sections && left.revision != right.revision)
                let kept = left.sections.filter { $0.state == .retained }
                let runtime = try #require(kept.first { $0.detail == .runtime })
                #expect(runtime.text?.split(separator: ",").first == "reply")
                let meter = turn.input.applicationInstructions.split(separator: "\n").last
                let usage = kept.filter { $0.detail == .windowUsage }.compactMap(\.text)
                if let meter, meter.contains("Frame input ~") {
                    #expect(usage == [String(meter)])
                } else {
                    #expect(usage.isEmpty)
                }
                let user = try #require(kept.first { $0.kind == .input })
                #expect(user.role == .user && user.messageID == turn.origin && user.text == turn.input.currentMessage.text)
                let history = kept.filter { $0.kind == .history }
                #expect(history.compactMap(\.messageID) == turn.input.history.compactMap(\.sourceMessageID))
                #expect(history.compactMap(\.text) == turn.input.history.map(\.text))
                #expect(!kept.contains { $0.messageID == turn.task })
                let call = turn.path + "&call=\(turn.reply)"
                let cursor = call + "&revision=\(left.revision)&page=0"
                #expect(try await s.read(call, s.author) == left)
                #expect(try await s.read(cursor, s.author) == left)
                try await s.reject(cursor, s.peer, .conflict)
                try await s.reject(cursor + "&originals=\(user.id)", s.author, .conflict)
                try await s.reject(call + "&revision=\(left.revision)&page=1", s.author, .conflict)
                try await s.reject(call + "&revision=\(UUID())&page=0", s.author, .conflict)
                if let earlier = left.earlier {
                    let previous = try await s.read(turn.path + "&call=\(earlier)", s.author)
                    #expect(previous.callID == earlier && previous.later == left.callID && previous.ordinal + 1 == left.ordinal)
                } else {
                    #expect(left.ordinal == 1)
                }
            }
            try await s.reject(first.path + "&call=\(next.reply)", s.peer, .notFound)
            let after = await service.store.snapshot()
            #expect(after.app.revision == state.app.revision && after.app.metrics.requests == state.app.metrics.requests)
            #expect(Set(after.context.calls.keys) == Set(state.context.calls.keys))

            // A real change to a previous exchange invalidates the next
            // document's cursor and removes both roles, including their links.
            let old = try await s.read(next.path, s.peer)
            try await s.exclude(first)
            try await s.reject(next.path + "&call=\(old.callID)&revision=\(old.revision)&page=0", s.peer, .conflict)
            let updated = try await s.read(next.path, s.peer)
            #expect(updated.callID == old.callID && updated.revision != old.revision)
            #expect(!updated.sections.contains { $0.messageID == first.origin || $0.messageID == first.task })
            #expect(!updated.sections.contains { $0.text?.contains("茶点") == true })
            #expect(updated.sections.contains { $0.messageID == next.origin && $0.state == .retained })
        }
    }

    @Test func multibytePagesReassembleExactlyAndOldSingleMessageDeliveryStaysOutside() async throws {
        try await WorkspaceSessionTests.isolated { app, service in
            let s = try await Session(app, service)
            let text = "Atlas " + String(repeating: "东桥🌉", count: 1_700) + " 到站"
            let turn = try await s.send(text, answer: "Arrived.", from: s.author, in: s.chat)
            let first = try await s.read(turn.path, s.peer)
            try #require(first.pageCount > 1)
            let cursor = turn.path + "&call=\(first.callID)&revision=\(first.revision)"
            var chunks: [ChatContextDocument.Section] = []
            for index in 0..<first.pageCount {
                let page = try await s.read(cursor + "&page=\(index)", s.peer)
                #expect(page.page == index && page.revision == first.revision && page.pageCount == first.pageCount)
                chunks += page.sections.filter { $0.messageID == turn.origin && $0.kind == .input }
            }
            try #require(chunks.count >= 2)
            #expect(!chunks[0].continued && chunks.dropFirst().allSatisfy(\.continued))
            #expect(Set(chunks.map(\.id)).count == 1)
            #expect(chunks.compactMap(\.text).joined().utf8.elementsEqual(turn.input.currentMessage.text.utf8))
            try await s.exclude(turn)
            try await s.reject(cursor + "&page=1", s.peer, .forbidden)

            let legacy = try await s.send("Atlas single", answer: "Single.", from: s.peer, in: s.adjacent, legacySingle: true)
            let state = await service.store.snapshot()
            #expect(state.context.requests[legacy.task]?.selection?.messageOnly == true)
            #expect(state.context.calls[legacy.reply]?.documentFrame == nil)
            try await s.reject(legacy.path, s.peer, .notFound)
            try await s.reject(legacy.path + "&call=\(legacy.reply)", s.author, .notFound)
        }
    }

    @Test func callerCannotChangeAuthorityWithQueryParametersOrBorrowANeighbouringCall() async throws {
        try await WorkspaceSessionTests.isolated { app, service in
            let s = try await Session(app, service)
            let a = try await s.send("Atlas North", answer: "North", from: s.author, in: s.chat)
            let b = try await s.send("Atlas South", answer: "South", from: s.peer, in: s.adjacent)
            let state = await service.store.snapshot()
            let page = try await s.read(a.path, s.peer)
            let call = a.path + "&call=\(page.callID)"
            let cursor = call + "&revision=\(page.revision)"
            for bad in [a.endpoint, a.endpoint + "?task=x", a.path + "&task=\(a.task)", a.path + "&call=x",
                        a.path + "&device=\(s.author.deviceID)", a.path + "&page=0", call + "&page=1",
                        cursor + "&page=-1", cursor + "&originals=-1", cursor + "&page=0&page=1"] {
                try await s.reject(bad, s.peer, .badRequest)
            }
            try await s.reject(a.endpoint + "?task=\(UUID())", s.peer, .notFound)
            try await s.reject(a.endpoint + "?task=\(b.task)", s.peer, .notFound)
            try await s.reject(a.path + "&call=\(b.reply)", s.peer, .notFound)
            try await s.reject(b.path + "&call=\(a.reply)", s.author, .notFound)
            let missing = Request(application: app, method: .GET, url: URI(string: a.path), on: app.eventLoopGroup.next())
            let unauthorized = try await app.responder.current.respond(to: missing).get()
            #expect(unauthorized.status == .unauthorized)
            _ = try await service.revoke(s.peer.deviceID, deviceID: s.author.deviceID)
            try await s.reject(cursor + "&page=0", s.peer, .unauthorized)
            let live = try await s.read(a.path, s.author)
            #expect(live.callID == a.reply && live.sections == page.sections)
            let after = await service.store.snapshot()
            #expect(Set(after.context.calls.keys) == Set(state.context.calls.keys))
            #expect(after.app.metrics.requests == state.app.metrics.requests)
        }
    }

    @Test(arguments: [false, true])
    func previousPageCannotSurviveExclusionOrModelChange(_ switchModel: Bool) async throws {
        try await WorkspaceSessionTests.isolated { app, service in
            let s = try await Session(app, service)
            let turn = try await s.send("Atlas 轻舟", answer: "轻舟", from: s.author, in: s.chat)
            let page = try await s.read(turn.path, s.peer)
            let state = await service.store.snapshot()
            if switchModel {
                let route = try #require(ChatModelRoute(s.other, in: state.app))
                _ = try await service.selectChatModel(s.other.id, in: s.chat, deviceID: s.peer.deviceID,
                                                      expecting: route, previous: s.model.id)
            } else {
                try await s.exclude(turn)
            }
            try await s.reject(turn.path + "&call=\(page.callID)&revision=\(page.revision)&page=0", s.peer, .forbidden)
            try await s.reject(turn.path, s.author, .forbidden)
            let after = await service.store.snapshot()
            #expect(Set(after.context.calls.keys) == Set(state.context.calls.keys))
            #expect(after.app.metrics.requests == state.app.metrics.requests)
        }
    }
}
#endif
