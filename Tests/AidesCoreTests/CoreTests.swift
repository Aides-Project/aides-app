import AidesCore
import Foundation
import Testing

/// The pre-Run wire fixture is intentionally independent of the new encoder.
private struct LegacyTask: Codable, Sendable {
    var id = UUID()
    var title = "Legacy task"
    var threadID: UUID?
    var kind: String
    var parentID: UUID?
    var scheduleID: UUID?
    var instruction = "Original input"
    var result: String?
    var approvedCloud = false
    var status = "queued"
    var createdAt = Date(timeIntervalSince1970: 1_800_000_000)
    var updatedAt = Date(timeIntervalSince1970: 1_800_000_000)
}

private struct LegacyState: Codable, Sendable {
    var revision = 17
    var threads: [Chat]
    var projects: [Project]
    var tasks: [LegacyTask]
    var models: [ModelProfile] = []
    var devices: [PairedDevice] = []
    var settings = PreferenceSettings()
    var metrics = UsageMetrics()
    var schedules: [LegacyWorkspaceValue] = []
}

@Test func onlyInteractiveChatRepliesCanRun() throws {
    #expect(AppState().chats.isEmpty)
    let secretary = Chat(title: "Legacy Secretary", role: .secretary)
    let project = Chat(title: "Project", role: .project)
    let review = LegacyTask(kind: "review")
    let state = LegacyState(threads: [secretary, project], projects: [], tasks: [
        LegacyTask(threadID: secretary.id, kind: "conversation"),
        LegacyTask(threadID: project.id, kind: "conversation"),
        LegacyTask(kind: "reminder", scheduleID: UUID()),
        LegacyTask(kind: "mail"), review, LegacyTask(kind: "analysis"),
        LegacyTask(kind: "analysis", scheduleID: UUID()),
        LegacyTask(kind: "analysis", parentID: review.id),
        LegacyTask(kind: "codeProposal"),
        LegacyTask(threadID: project.id, kind: "conversation", scheduleID: UUID()),
        LegacyTask(threadID: project.id, kind: "conversation", parentID: review.id)
    ])
    let restored = try AppJSON.decoder().decode(AppState.self, from: AppJSON.encoder().encode(state))
    #expect(restored.tasks.filter(\.isChatReply).map(\.id) == Array(state.tasks.prefix(2)).map(\.id))
    #expect(restored.tasks.count == state.tasks.count)
    let summaries = String(decoding: try AppJSON.encoder().encode(restored.tasks), as: UTF8.self)
    #expect(!summaries.contains("Original input") && !summaries.contains("parentID"))
}

@Test func storeRestoresTheOriginalChatAndRevision() async throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    var initial = AppState()
    let chat = Chat(title: "Existing chat", role: .task)
    initial.chats = [chat]
    let first = try StateStore(directory: directory, defaultState: initial)
    let id = chat.id
    try await first.update { state in
        state.chats[0].messages.append(Message("Preserve this", role: .user))
        state.revision = 1
    }
    let restored = try StateStore(directory: directory, defaultState: AppState())
    let restoredState = await restored.snapshot()
    #expect(restoredState.revision == 1)
    #expect(restoredState.chats[0].id == id)
    #expect(restoredState.chats[0].messages[0].text == "Preserve this")
}

@Test func opensLegacyWorkspaceWithOriginalChatAndProjectIDs() async throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let project = Project(name: "Legacy project", directory: nil)
    var chat = Chat(title: "Legacy chat", role: .task, projectID: project.id)
    let message = Message("Keep this history", role: .user)
    chat.messages = [message]
    let reply = LegacyTask(title: "Legacy reply", threadID: chat.id, kind: "conversation", instruction: message.text)
    let legacy = LegacyState(threads: [chat], projects: [project], tasks: [reply])
    _ = try StateStore(directory: directory, defaultState: legacy)
    let migrated = try StateStore(directory: directory, defaultState: AppState())
    let snapshot = await migrated.snapshot()
    #expect(snapshot.revision == 17)
    #expect(snapshot.projects.first?.id == project.id)
    #expect(snapshot.chats.first?.id == chat.id)
    #expect(snapshot.chats.first?.projectID == project.id)
    #expect(snapshot.chats.first?.messages.first?.id == message.id)
    #expect(snapshot.chats.first?.messages.first?.text == "Keep this history")
    #expect(snapshot.tasks.first?.id == reply.id)

    let json = try #require(JSONSerialization.jsonObject(with: AppJSON.encoder().encode(snapshot)) as? [String: Any])
    let tasks = try #require(json["tasks"] as? [[String: Any]])
    #expect(json["threads"] != nil)
    #expect(tasks.first?["threadID"] as? String == chat.id.uuidString)
    #expect(tasks.first?["kind"] as? String == "conversation")
}

@Test func legacyReadersReceiveBodiesOnlyFromTheMatchingSnapshot() throws {
    var state = AppState()
    var chat = Chat(title: "Test", role: .task)
    let user = Message("user-marker", role: .user)
    let answer = Message("assistant-marker", role: .assistant)
    chat.messages = [user, answer]
    var summary = RunSummary(title: "Reply", chatID: chat.id, id: answer.id, inputMessageID: user.id)
    summary.status = .completed
    state.chats = [chat]
    state.tasks = [summary]
    let old = try AppJSON.decoder().decode(LegacyState.self, from: AppJSON.encoder().encode(state))
    #expect(old.tasks.first?.instruction == user.text && old.tasks.first?.result == answer.text)
    #expect(old.schedules.isEmpty && old.tasks.first?.kind == "conversation")

    struct OldPatch: Decodable { let task: LegacyTask }
    let patch = ReplyPatch(task: summary, chatID: chat.id, originMessageID: user.id)
    let bytes = try AppJSON.encoder().encode(patch)
    let delta = try AppJSON.decoder().decode(OldPatch.self, from: bytes)
    #expect(delta.task.instruction.isEmpty && delta.task.result == nil)
    #expect(!String(decoding: bytes, as: UTF8.self).contains("-marker"))
    state.chats = []
    let filtered = try AppJSON.decoder().decode(LegacyState.self, from: AppJSON.encoder().encode(state))
    #expect(filtered.tasks.first?.instruction == "" && filtered.tasks.first?.result == nil)
}
