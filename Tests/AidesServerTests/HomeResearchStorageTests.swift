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
        var withdrawn = state
        withdrawn.contextVisibility = [pin.origin: state.app.revision + 1]
        #expect(try withdrawn.homeSnapshot(for: f.owner, now: .now).research?.isEmpty == true)
        #expect(throws: (any Error).self) { try withdrawn.researchDetail(receipt.reference, device: f.owner) }
        var paused = state
        paused.disabledMemory = [.project(f.project.id)]
        #expect(try paused.homeSnapshot(for: f.owner, now: .now).research?.isEmpty == true)
        #expect(throws: (any Error).self) { try paused.validateHomeResearch(pin, model: model) }
        #expect(state.context.calls.isEmpty)
    }

    /// Optional compatibility probe against an existing pre-feature binary.
    /// Its offline inspector opens SQLite read-only, without starting a server.
    private func inspectEarlierHost(_ f: OperationFixture, shouldRead: Bool) throws {
        guard let path = ProcessInfo.processInfo.environment["AIDES_HOME_RESEARCH_PREVIOUS_HOST"] else { return }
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
        if !shouldRead { #expect(reason.contains("Unsupported or incomplete context authorization record")) }
        print("HomeResearch previous offline inspector, before confirmation", shouldRead,
              "exit", process.terminationStatus, reason)
    }
}
