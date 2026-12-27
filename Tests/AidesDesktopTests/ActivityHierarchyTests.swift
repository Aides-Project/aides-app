import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct ActivityHierarchyTests {
    @Test func runningServiceDecisionMovesToAttentionAndUnknownTakesPrecedence() {
        let chat = Chat(title: "Example", role: .task)
        var run = RunSummary(title: "Example", chatID: chat.id)
        run.status = .running
        run.hasOperations = true
        let pending = Set([run.id])
        let current = AreaRunFeed.Row(summary: run, chat: chat, unknown: false)
        let ambiguous = AreaRunFeed.Row(summary: run, chat: chat, unknown: true)
        #expect(ActivitySection.section(current, servicePending: []) == .running)
        #expect(ActivitySection.section(current, servicePending: pending) == .review)
        #expect(ActivitySection.section(ambiguous, servicePending: pending) == .verify)
        #expect(SidebarActivity(receipts: [], runs: [ambiguous], servicePending: pending).pending == 1)
        run.status = .completed
        let complete = AreaRunFeed.Row(summary: run, chat: chat, unknown: false)
        #expect(ActivitySection.section(complete, servicePending: pending) == .history)
    }

    @Test func onlyCurrentLeaseCanReportQuestionsAndReadSuccess() async throws {
        let host = ProjectActivityInboxTests.Fixture()
        let inbox = await host.open()
        #expect(inbox.hasRead)
        inbox.serviceQuestion(host.key, pending: true)
        #expect(inbox.servicePending == [host.key])
        host.client.invalidate()
        #expect(inbox.servicePending.isEmpty)
        inbox.serviceQuestion(host.key, pending: true)
        #expect(inbox.servicePending.isEmpty)
        let old = ProjectActivityInboxTests.Fixture()
        old.modern = false
        let unsupported = await old.open()
        #expect(!unsupported.hasRead && unsupported.message != nil)
    }

    @Test func simultaneousServiceObserversShareOnlyMetadata() async throws {
        let workspace = Workspace(preview: true)
        workspace.isConnected = true
        let session = try #require(ChatSession(workspace))
        let key = PendingServiceQuestions.Key(session: session, run: UUID())
        let poll = PendingServiceQuestions()
        let prompt = ServiceApprovalPrompt(id: UUID(), operationID: UUID(), provider: "Demo",
            account: "Account", tool: "Tool", message: "Private", question: "Test", choices: [], expiresAt: .now)
        var reads = 0
        var updates = [ServiceApprovalState]()
        func watch() async {
            await poll.watch(key, read: {
                reads += 1
                try await Task.sleep(for: .milliseconds(50))
                return ServiceApprovalState(prompt: prompt)
            }, receive: { update in
                if let state = try? update.get() { updates.append(state) }
                return false
            })
        }
        let activity = Task { await watch() }
        let chat = Task { await watch() }
        await activity.value
        await chat.value
        #expect(reads == 1 && updates.count == 2)
        #expect(updates.allSatisfy { $0.prompt == nil && $0.promptID == prompt.id && $0.operationID == prompt.operationID })
        await watch()
        #expect(reads == 2 && updates.count == 3)
    }

    @Test func interruptedDecisionCannotBecomeAnotherApprovalFromStaleSnapshot() async throws {
        let host = ProjectActivityInboxTests.Fixture()
        let inbox = await host.open()
        let row = try #require(inbox.items.first)
        await inbox.inspect(row)
        let review = try #require(inbox.reviewing)
        await inbox.decide(row, allow: true, review: review)
        host.status = "waiting"
        await inbox.reload()
        let unconfirmed = try #require(inbox.items.first)
        #expect(ActivitySection.section(unconfirmed) == .verify)
        await inbox.inspect(unconfirmed)
        await inbox.decide(row, allow: true, review: review)
        #expect(inbox.reviewing == nil && host.requests.count(where: { $0["allow"] != nil }) == 1)
    }
}
