import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Foundation
import Synchronization
import Testing

/// Only the transport is replaced. Exercise the regular consent, dispatch,
/// invalidation and completion paths, including a change during the first call.
struct FollowUpCloudTests {
    @Test(arguments: [ChatFollowUpMode.queue, .steer],
          ["approved", "quoted", "revoked", "rotated", "changed", "legacy", "shared", "empty", "lookup", "source", "stale"])
    func recheckEachDelivery(_ mode: ChatFollowUpMode, _ change: String) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let store = f.service.store
        let connection = CloudConnection(method:.openAIKey,isEnabled:true,modelCount:1,credentialRevision:1)
        let model = ModelProfile(name:"Test",kind:.openAI,endpoint:"",model:"fixture",
                                 hasCredential:true,connectionID:connection.id)
        let sourceNote = ContextNote(scope: .project(f.project.id), value: "Garden meeting TS48")
        try await store.update { state in
            if change == "source" {
                var note = sourceNote
                note.eligible = true
                try state.editMemory(.init(state.memorySettings.revision, .save(note)), device: f.owner)
            }
            state.app.cloudConnections = [connection]
            state.app.models = [model]
            state.app.settings.preference = "A private style choice PT83"
            state.app.settings.preferenceRevision = 19
            state.revise()
        }
        let start = await store.snapshot()
        let key = try start.keyFiles(for:connection).id(for:model)
        try f.service.host.saveAPIKey("fixture-only", for:key)
        let route = try #require(ChatModelRoute(model,in:start.app))
        let preference = start.app.settings.preferenceRevision
        let question = "Draft a short welcome for our guests."
        let text = change == "quoted" ? "请翻译这句：「只在本机处理。」" : "Mention our new garden HL32."
        // Workspace.send omits preference approval for a plain cloud message.
        // Keep an older client's explicit preference grant as a separate control.
        let permitsPreference = change == "legacy" || change == "shared"
        let succeeds = change == "approved" || change == "quoted" || permitsPreference || change == "empty"
        var selection = TurnSelection(revision: try #require(start.contextRevision))
        selection.modelID = route.modelID
        selection.connectionID = route.connectionID
        selection.credentialRevision = route.credentialRevision
        selection.preferenceRevision = change == "stale" ? preference - 1 : preference
        if change == "shared" { selection.approvePreference = true }
        if change == "lookup" { selection.lookup = true }
        if change == "source" { selection.approved = [sourceNote.id] }
        let reviewed = ["shared", "empty", "lookup", "source", "stale"].contains(change)
        let source = NewMessage(text:question,modelID:model.id,approveCloud:true,
            cloudPreferenceRevision:permitsPreference ? preference : nil,
            computerObservation:nil,attachments:nil,toolkitResourceID:nil,toolkitMailAccountID:nil,
            selection:reviewed ? selection : nil, expectedRoute:route,requestID:UUID())
        _ = try await f.service.message(in:f.chat.id,input:source,deviceID:f.owner)
        let parent = try #require(try await store.claimQueuedReply())
        let current = await store.snapshot()
        if change == "source" {
            let frozen = try #require(current.context.requests[parent.run.id]?.basis)
            let note = try #require(current.context.notes[sourceNote.id])
            try #require(frozen.allows(note))
        }
        let run = try #require(current.chatState(for:f.peer).tasks.first { $0.id == parent.run.id })
        let workspace = try #require(current.workspaceID)
        @Sendable func submit(_ value: String, allow: Bool, revision: Int?) async throws -> AppState {
            let request = ChatFollowUpRequest(workspaceID:workspace,chatID:f.chat.id,taskID:run.id,
                originMessageID:parent.origin,attemptID:run.followUpAttemptID,requestID:UUID(),mode:mode,
                text:value,expectedRoute:route,approveCloud:allow,cloudPreferenceRevision:revision)
            return try await f.service.followUp(in:f.chat.id,input:request,deviceID:f.peer)
        }
        let secret = "sk-" + String(repeating:"A",count:36)
        await #expect(throws:(any Error).self) { try await submit("Unapproved DY23", allow:false,revision:preference) }
        await #expect(throws:(any Error).self) { try await submit("No review VG41", allow:true,revision:nil) }
        await #expect(throws:(any Error).self) { try await submit("Outdated NG83", allow:true,revision:preference + 1) }
        await #expect(throws:(any Error).self) { try await submit(secret, allow:true,revision:preference) }
        await #expect(throws:(any Error).self) { try await submit("这段信息只用本机处理。", allow:false, revision:preference) }
        #expect(await store.snapshot().chatState(for:f.owner).chatFollowUps.isEmpty)
        if ["lookup", "source", "stale"].contains(change) {
            await #expect(throws:(any Error).self) { try await submit(text,allow:true,revision:preference) }
            let rejected = await store.snapshot()
            #expect(rejected.context.calls.isEmpty && rejected.runs.count == 1)
            #expect(rejected.chatState(for:f.owner).chatFollowUps.isEmpty)
            return
        }
        let bodies = Mutex<[String]>([])
        let client = ModelClient(exchange:{ outbound in
            let body = String(decoding:try #require(outbound.httpBody),as:UTF8.self)
            let step = bodies.withLock { $0.append(body); return $0.count }
            for forbidden in [secret,"fixture-only","DY23","VG41","NG83","FX29"] { #expect(!body.contains(forbidden)) }
            #expect(body.contains("PT83") == (permitsPreference && (step == 1 || mode == .steer)))
            if step == 1 {
                try #require(body.contains(question) && !body.contains(text))
                let state = try await submit(text,allow:true,revision:preference)
                try #require(state.chatFollowUps.first?.mode == mode)
                if !succeeds {
                    try await store.update { live in
                        if change == "revoked" { live.app.cloudConnections?[0].isEnabled = false }
                        else if change == "changed" { live.app.settings.preferenceRevision += 1 }
                        else { live.app.cloudConnections?[0].credentialRevision = 2 }
                        live.revise()
                    }
                    await #expect(throws:(any Error).self) {
                        try await submit("Stale recipient FX29",allow:true,revision:preference)
                    }
                }
            } else {
                #expect(succeeds && step == 2)
                #expect(body.contains(text))
                if mode == .steer { #expect(body.contains(question) && !body.contains("Welcome NK48")) }
                else { #expect(body.contains("Welcome NK48")) }
            }
            let reply = step == 1 ? "Welcome NK48" : "Welcome to our garden HL32"
            let json: [String:Any] = ["status":"completed","output":[["type":"message","role":"assistant",
                "content":[["type":"output_text","text":reply]]]],"usage":["input_tokens":25,"output_tokens":5]]
            return HTTPPayload(statusCode:200,body:try JSONSerialization.data(withJSONObject:json))
        }, exchangeLines:{ _,_ in throw ModelExecutionError.unavailable })
        let gateway = ModelGateway(host:f.service.host,store:store,chatGPT:f.service.chatGPT,
                                   localModels:f.service.localModels,client:client)
        func execute(_ claim: ClaimedReply) async -> WorkStatus {
            await AgentRuntime(claim,gateway:gateway,notifications:ReplyNotifications(),
                               registry:.init(workspace:f.service.host.directory),useLoop:true).run()
        }
        let result = await execute(parent)
        let projected = await store.snapshot().chatState(for:f.peer)
        let update = try #require(projected.chatFollowUps.first { $0.taskID == parent.run.id })
        if mode == .queue, let next = try await store.claimQueuedReply() {
            try #require(next.run.id == update.queuedTaskID)
            let status = await execute(next)
            if succeeds { #expect(status == .completed) }
        }
        let final = await store.snapshot()
        let messages = try #require(final.app.chats.first?.messages)
        if succeeds {
            #expect(result == .completed)
            #expect(update.status == (mode == .queue ? .queued : .applied))
            #expect(messages.last?.text == "Welcome to our garden HL32")
            #expect(messages.contains { $0.text == "Welcome NK48" } == (mode == .queue))
            let reopened = try await AidesService(host:f.service.host)
            let restored = await reopened.store.snapshot()
            #expect(restored.runs.map(\.id) == final.runs.map(\.id))
            #expect(restored.chatState(for:f.peer).chatFollowUps == final.chatState(for:f.peer).chatFollowUps)
        } else {
            #expect(!messages.contains { $0.text == "Welcome to our garden HL32" })
        }
        #expect(bodies.withLock { $0.count } == (succeeds ? 2 : 1))
    }
}
