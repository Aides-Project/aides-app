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

extension ActivityHierarchyTests {
    @Test func staleApprovalCannotResumeAnUnconfirmedOperation() {
        let now = Date(timeIntervalSince1970: 500)
        let review: ComponentJSON = .object([
            "operation": .string("post"), "target": .string("service"),
            "effects": .array([.string("outbound")]), "arguments": .string("{}")
        ])
        let row: ComponentJSON = .object([
            "operationID": .string(UUID().uuidString), "timestamp": .number(500),
            "digest": .string(String(repeating: "a", count: 64)), "review": review,
            "summary": .string("post\noutbound\nservice\n\n\n{}")
        ])
        var details = OperationDetails(entries: [], sequence: 1, componentReview: row)
        #expect(details.control(at: now) == .review)
        #expect(details.componentDeadline == now.addingTimeInterval(300))
        #expect(details.control(at: now.addingTimeInterval(300)) == .expired)
        details.decisionStatus = "unknown"
        #expect(details.control(at: now) == .stop)
        #expect(details.decision(approve: true, at: now) == nil)
        details.decisionStatus = nil
        details.componentReview = row.updating("status", .string("unknown"))
        #expect(details.componentDeadline == nil)
        #expect(details.decision(approve: false, at: now) == nil)
        #expect(details.control(at: now) == .stop)
    }
}

extension ActivityHierarchyTests {
    @Test func projectReviewIdentifiesTheFileAndFlagsPartialDeliveryWithoutChangingSelection() {
        let item = ProjectEditItem(id: UUID(), kind: .modify, name: "A · B.md", destination: nil,
            before: "Before", after: "After", beforeDigest: nil, afterDigest: nil, beforeBytes: 6,
            afterBytes: 5, status: .pending)
        var plan = ProjectEditPlan(id: UUID(), run: UUID(), project: UUID(), device: UUID(), undoOf: nil,
            expires: .now.addingTimeInterval(100), recoveryExpires: .now.addingTimeInterval(3600),
            sequence: 1, fingerprint: String(repeating: "b", count: 64), items: [item])
        #expect(plan.reviewTitle.contains("A · B.md"))
        #expect(!plan.hasUnknownOutcome)
        var choice = ProjectEditSelection()
        choice.set(item, accepted: true)
        #expect(choice.decision(for: plan, at: .now)?.selected == [item.id])
        plan.sequence = 2
        for status in [ProjectEditStatus.dispatched, .unknown] {
            plan.items[0].status = status
            #expect(plan.hasUnknownOutcome)
            #expect(plan.reviewState == L10n.text("Unknown result"))
            #expect(choice.decision(for: plan, at: .now) == nil)
        }
        plan.items[0].status = .verified
        #expect(!plan.hasUnknownOutcome)
    }
}
