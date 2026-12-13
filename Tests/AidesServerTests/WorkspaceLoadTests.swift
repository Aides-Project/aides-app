@testable import AidesCore
@testable import AidesServer
import Foundation
import Testing

struct WorkspaceLoadTests {
    private struct Sample {
        let traffic: StoreWriteTraffic
        let events: Int
        let draft: Int
    }

    @Test func counterStillWritesSnapshotWhileDraftCostIsIndependentOfHistory() async throws {
        let small = try await measure(messages: 100)
        let large = try await measure(messages: 10_000)
        #expect(large.events > small.events * 80)
        #expect(large.traffic.snapshotBytes > small.traffic.snapshotBytes * 80)
        #expect(large.traffic.nextPrivateBytesEncoded > small.traffic.nextPrivateBytesEncoded * 80)
        #expect(large.draft == small.draft)
    }

    private func measure(messages count: Int) async throws -> Sample {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = try Host(environment: ["AIDES_DATA_DIR": root.appending(path: "workspace").path])
        let service = try await AidesService(host: host)
        let device = try await service.pair(code: host.createInvite(), name: "Fixture").deviceID
        let store = service.store
        let text = String(repeating: "x", count: 64)
        let chatID = UUID()
        let origin = Message(text, role: .user)
        let work = WorkItem(title: "Fixture", chatID: chatID, kind: .chat)
        try await store.update { state in
            var chat = Chat(title: "Fixture", role: .task, id: chatID)
            for _ in 0..<(count / 2 - 1) {
                let user = Message(text, role: .user)
                let reply = Message(text, role: .assistant)
                chat.messages += [user, reply]
                state.context.summaries[reply.id] = TurnSummary(chatID: chatID, user: user.id,
                    reply: reply.id, excerpt: "private-summary", revision: 1)
            }
            chat.messages += [Message(text, role: .user), origin]
            state.app.chats = [chat]
            state.app.tasks = [work]
            state.app.tasks[0].status = .running
            state.replyMessages[work.id] = origin.id
            state.revise()
        }

        let before = await store.snapshot()
        await store.beginMeasuringWrites()
        try await store.update { state in
            state.app.metrics.requests += 1
            state.revise()
        }
        let after = await store.snapshot()
        let writes = await store.measuredWrites
        let traffic = try #require(writes)
        #expect(traffic.commits == 1)
        let snapshotBytes = try AppJSON.encoder().encode(after).count
        #expect(traffic.snapshotBytes == snapshotBytes)
        #expect(traffic.previousPrivateBytesEncoded > 0)
        #expect(traffic.previousPrivateBytesEncoded == traffic.nextPrivateBytesEncoded)
        #expect(traffic.privateBytesWritten == 0 && traffic.privateRowsChanged == 0)

        let snapshot = try await service.state(after: before.app.revision, deviceID: device)
        let events = try AppJSON.encoder().encode(snapshot)
        #expect(snapshot.chats.first?.messages.count == count)
        #expect(events.range(of: Data("private-summary".utf8)) == nil)
        #expect(events.range(of: Data("\"threads\"".utf8)) != nil)

        let notifications = ReplyNotifications()
        let token = AttemptToken(workspaceID: try #require(after.workspaceID), taskID: work.id, attemptID: UUID())
        await notifications.begin(token, chatID: chatID, origin: origin.id)
        let stream = try await notifications.openStream(token)
        await notifications.append("草稿", owner: token, stream: stream)
        let preview = try await notifications.preview(after: nil, byteCount: 0)
        let draft = try AppJSON.encoder().encode(preview)
        #expect(preview.preview?.text == "草稿")
        #expect(draft.range(of: Data("\"threadID\"".utf8)) != nil)
        #expect(draft.range(of: Data(text.utf8)) == nil)
        #expect(await store.measuredWrites == traffic)
        #expect(await store.snapshot().app.revision == snapshot.revision)
        print("workspace-load messages=\(count) events=\(events.count) snapshotWritten=\(traffic.snapshotBytes) " +
              "oldRowsEncoded=\(traffic.previousPrivateBytesEncoded) newRowsEncoded=\(traffic.nextPrivateBytesEncoded) " +
              "privateWritten=\(traffic.privateBytesWritten) draft=\(draft.count)")
        return Sample(traffic: traffic, events: events.count, draft: draft.count)
    }
}
