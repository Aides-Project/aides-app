import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct HomeResearchStorageTests {
    @Test func shortLabelsStayIntactAndLongLabelsEndAtAWord() {
        let short = "The lamps arrive on different dates. Is there a full day to set up?"
        #expect(ServerState.researchTitle(short) == short)
        let words = String(repeating: "abcdefg ", count: 20)
        #expect(ServerState.researchTitle(words).hasSuffix("abcdefg…"))
        #expect(ServerState.researchTitle(String(repeating: "灯", count: 110)).count == 109)
    }

    @Test func onlyTheRunningResearchAttemptCanFreeOneIndependentChat() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let service = try await SubscriptionBudgetTests.subscriptionHost(f.service.host) { "" }
        let model = try await SubscriptionBudgetTests.authorize(service, device: f.owner)
        _ = try await service.enableCloudConnection(#require(model.connectionID), deviceID: f.owner)
        let chats = (0..<3).map { Chat(title: "Other \($0)", role: .task) }
        try await service.store.update { state in
            state.app.chats += chats
            state.revise()
        }
        let id = try await service.bootstrap(deviceID: f.owner).cursor.workspaceID
        for chat in [f.chat, chats[0]] {
            let proposal = HomeResearchProposal(workspaceID: id, requestID: UUID(), chatID: chat.id,
                modelID: model.id, question: "Compare a week with ten days.")
            let review = try await service.researchPreview(proposal, device: f.owner)
            _ = try await service.researchConfirm(review, device: f.owner)
        }
        let active = try #require(try await service.store.claimQueuedReply())
        try #require(active.isHomeResearch && active.chatID == f.chat.id)
        for chat in chats.dropFirst() {
            let input = NewMessage(text: "How many days in May?", modelID: f.model.id,
                approveCloud: false, cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil,
                toolkitResourceID: nil, toolkitMailAccountID: nil)
            _ = try await service.message(in: chat.id, input: input, deviceID: f.peer)
        }

        var state = await service.store.snapshot()
        try #require(state.runs.map(\.status) == [.running, .queued, .queued, .queued])
        #expect(try state.claimReply(alongside: active.owner) == nil)
        let callID = UUID()
        try state.reserveCall(callID, for: active, purpose: .reply, modelID: model.id)
        #expect(try state.claimReply(alongside: active.owner) == nil)
        state.context.calls[callID]?.dispatchedAt = .now
        #expect(try state.claimReply() == nil)
        #expect(try state.claimReply(alongside: .init(workspaceID: id, taskID: active.run.id,
                                                       attemptID: UUID())) == nil)

        var received = state
        received.context.calls[callID]?.receivedAt = .now
        #expect(try received.claimReply(alongside: active.owner) == nil)
        var blocked = state
        // Simulate an admitted legacy send in the occupied chat. Nothing
        // queued behind it can overtake it, even with a fresh owner token.
        for index in 2...3 {
            let original = blocked.runs[index]
            blocked.runs[index] = Run(chatID: f.chat.id, input: Message("Also this.", role: .user),
                modelID: f.model.id, authority: original.authority, id: original.id)
        }
        #expect(try blocked.claimReply(alongside: active.owner) == nil)

        let foreground = try #require(try state.claimReply(alongside: active.owner))
        #expect(foreground.chatID == chats[1].id && !foreground.isHomeResearch)
        #expect(try state.claimReply(alongside: active.owner) == nil)
        #expect(try state.claimReply(alongside: foreground.owner) == nil)
        #expect(state.runs.map(\.status) == [.running, .queued, .running, .queued])
        state.recoverChatQueue()
        #expect(state.runs.map(\.status) == [.failed, .queued, .waiting, .queued])
        #expect(state.researchFailureReason(for: state.runs[0]) == .deliveryUnknown)
    }

    @Test func reviewLeaseIsBoundedDeviceSpecificAndSingleUse() throws {
        let now = ContinuousClock.now
        let first = UUID(), second = UUID()
        let tickets = HomeResearchReviews()
        tickets.issue("one", for: first, now: now)
        tickets.issue("two", for: second, now: now)
        #expect(throws: (any Error).self) { try tickets.consume("two", for: first, now: now) }
        try tickets.consume("one", for: first, now: now + .seconds(299))
        #expect(throws: (any Error).self) { try tickets.consume("one", for: first, now: now + .seconds(299)) }
        #expect(throws: (any Error).self) { try tickets.consume("two", for: second, now: now + .seconds(300)) }
    }

    @Test func sameChatCannotStandInForItsOriginalGrant() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let service = try await SubscriptionBudgetTests.subscriptionHost(f.service.host) { "" }
        let model = try await SubscriptionBudgetTests.authorize(service, device: f.owner)
        let initial = try await service.enableCloudConnection(#require(model.connectionID), deviceID: f.owner)
        let workspace = try await service.homeSnapshot(f.owner).workspaceID
        let proposal = HomeResearchProposal(workspaceID: workspace, requestID: UUID(), chatID: f.chat.id,
            modelID: model.id, question: "Compare two synthetic estimates, 7 and 9.")
        let review = try await service.researchPreview(proposal, device: f.owner)
        try inspectEarlierHost(f, shouldRead: true)
        let receipt = try await service.researchConfirm(review, device: f.owner)
        try inspectEarlierHost(f, shouldRead: false)
        let reopened = try await SubscriptionBudgetTests.subscriptionHost(f.service.host) { "" }
        let state = await reopened.store.snapshot()
        let pin = try #require(state.context.requests[receipt.id])
        #expect(pin.basisVersion == 3)
        #expect(state.app.chats.first?.modelID == initial.chats.first?.modelID)
        #expect(try state.homeSnapshot(for: f.owner, now: .now).research?.first?.reference == receipt.reference)
        #expect(try state.homeSnapshot(for: f.peer, now: .now).research?.isEmpty == true)
        var missing = pin
        missing.homeResearch = nil
        #expect(throws: StorageError.self) { try missing.validateFormat() }
        var changed = pin
        changed.basisVersion = 1
        #expect(throws: StorageError.self) { try changed.validateFormat() }
        let chat = try #require(state.app.chats.firstIndex { $0.id == receipt.chatID })
        let index = try #require(state.app.chats[chat].messages.firstIndex { $0.id == pin.origin })
        let question = state.app.chats[chat].messages[index]
        let active = try #require(state.app.models.first { $0.id == model.id })
        try state.validateHomeResearch(pin, model: active)
        #expect(try state.researchDetail(receipt.reference, device: f.owner).question == question.text)
        for replacement in [Message(question.text, role: .user, now: question.createdAt),
                            Message("Changed question.", role: .user, now: question.createdAt, id: question.id)] {
            var altered = state
            altered.app.chats[chat].messages[index] = replacement
            #expect(try altered.homeSnapshot(for: f.owner, now: .now).research?.isEmpty == true)
            #expect(throws: (any Error).self) { try altered.researchDetail(receipt.reference, device: f.owner) }
            #expect(throws: (any Error).self) { try altered.validateHomeResearch(pin, model: active) }
        }
        var paused = state
        paused.disabledMemory = [.project(f.project.id)]
        #expect(try paused.homeSnapshot(for: f.owner, now: .now).research?.isEmpty == true)
        #expect(throws: (any Error).self) { try paused.validateHomeResearch(pin, model: active) }
        #expect(state.context.calls.isEmpty)
    }

    @Test func comparisonGrantCannotBeReadAsQuestionOnlyOrOrdinaryLookup() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let service = try await SubscriptionBudgetTests.subscriptionHost(f.service.host) { "" }
        let model = try await SubscriptionBudgetTests.authorize(service, device: f.owner)
        _ = try await service.enableCloudConnection(#require(model.connectionID), deviceID: f.owner)
        let review = try await HomeResearchComparisonTests.approvedReview(service: service, owner: f.owner,
            destination: f.chat.id, modelID: model.id, question: "Compare both quotes.")
        try inspectEarlierHost(f, shouldRead: true, comparison: true)
        let receipt = try await service.researchConfirm(review, device: f.owner)
        try inspectEarlierHost(f, shouldRead: false, comparison: true)
        let reopened = try await SubscriptionBudgetTests.subscriptionHost(f.service.host) { "" }
        let state = await reopened.store.snapshot()
        let pin = try #require(state.context.requests[receipt.id])
        try pin.validateFormat()
        #expect(pin.basisVersion == 4)
        #expect(pin.basis?.workspaceRead?.hasSearchTargets == false)
        #expect(try state.researchDetail(receipt.reference, device: f.owner).materials == review.materials)
        for version in [1, 3] {
            var downgraded = pin
            downgraded.basisVersion = version
            #expect(throws: (any Error).self) { try downgraded.validateFormat() }
        }
        var unbound = pin
        unbound.homeResearch?.sourceEpoch = nil
        #expect(throws: (any Error).self) { try unbound.validateFormat() }
        var missing = pin
        missing.selection?.workspaceSources = nil
        #expect(throws: (any Error).self) { try missing.validateFormat() }
        var reversed = pin
        reversed.selection?.workspaceSources?.reverse()
        #expect(throws: (any Error).self) { try reversed.validateFormat() }
        var extra = pin
        extra.selection?.lookup = true
        #expect(throws: (any Error).self) { try extra.validateFormat() }
    }

    /// Optional compatibility probe against an existing pre-feature binary.
    /// Its offline inspector opens SQLite read-only, without starting a server.
    private func inspectEarlierHost(_ f: OperationFixture, shouldRead: Bool, comparison: Bool = false) throws {
        let host = comparison ? "AIDES_HOME_COMPARISON_PREVIOUS_HOST" : "AIDES_HOME_RESEARCH_PREVIOUS_HOST"
        guard let path = ProcessInfo.processInfo.environment[host] else { return }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = ["workspace-identity", "inspect"]
        let directory = try #require(realpath(f.service.host.directory.path, nil))
        defer { free(directory) }
        process.environment = ["AIDES_DATA_DIR": String(cString: directory), "TMPDIR": f.root.path,
                               "CFFIXED_USER_HOME": f.root.path, "PATH": "/usr/bin:/bin",
                               "AIDES_MODEL_CACHE_DIR": f.root.appending(path: "weights").path,
                               "HOME": f.root.path]
        let errors = Pipe()
        process.standardOutput = FileHandle.nullDevice
        process.standardError = errors
        try process.run()
        process.waitUntilExit()
        let reason = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        #expect((process.terminationStatus == 0) == shouldRead)
        if !shouldRead {
            #expect(reason.contains(comparison ? "research authorization is missing or changed" :
                "Unsupported or incomplete context authorization record"))
        }
        print("HomeResearch previous offline inspector, before confirmation", shouldRead,
              "exit", process.terminationStatus, reason)
    }
}
