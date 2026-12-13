import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct WorkspaceTransitionTests {
    private let local = "http://127.0.0.1:8317"
    private let remoteA = "https://a.example.test"
    private let remoteB = "https://b.example.test"

    @Test func localWorkspaceIsErasedOnlyAfterRemoteVerification() async throws {
        let test = try Fixture(mode: .local)
        try await test.controller.switchToRemote(fromLocalAt: local, location: test.localRoot.path, to: remoteA, confirmed: true)
        #expect(test.calls == [
            "save:checkingRemote", "stop", "verify", "save:erasingLocal",
            "erase", "clear:\(local)", "promote", "save:complete"
        ])
        #expect(try test.store.load() == WorkspaceConnection(mode: .remote(remoteA)))
        #expect(!FileManager.default.fileExists(atPath: test.localRoot.path))
        #expect(try String(contentsOf: test.externalFile, encoding: .utf8) == "external project")
    }

    @Test(arguments: [false, true])
    func missingConsentNeverErasesUserData(dataAppearsWhileStopping: Bool) async throws {
        let test = try Fixture(mode: .local)
        test.localHasData = !dataAppearsWhileStopping
        test.dataAppearsWhileStopping = dataAppearsWhileStopping
        await #expect(throws: ConnectionChangeError.confirmationRequired) {
            try await test.controller.switchToRemote(
                fromLocalAt: local, location: test.localRoot.path, to: remoteA, confirmed: false
            )
        }
        #expect(test.calls == (dataAppearsWhileStopping
            ? ["save:checkingRemote", "stop", "start", "discard", "save:complete"] : []))
        #expect(try test.store.load() == WorkspaceConnection(mode: .local))
        #expect(FileManager.default.fileExists(atPath: test.localRoot.path))
        #expect(!test.serverDisabled)
    }

    @Test func rejectedPairingRestoresTheLocalModeAndKeepsData() async throws {
        let test = try Fixture(mode: .local)
        test.failure = .pairing
        await #expect(throws: Failure.pairing) {
            try await test.controller.switchToRemote(fromLocalAt: local, location: test.localRoot.path, to: remoteA, confirmed: true)
        }
        #expect(test.calls == ["save:checkingRemote", "stop", "verify", "start", "discard", "save:complete"])
        #expect(try test.store.load() == WorkspaceConnection(mode: .local))
        #expect(!test.serverDisabled)
        #expect(FileManager.default.fileExists(atPath: test.localRoot.path))
    }

    @Test func restartBeforeRemoteVerificationOnlyRestoresLocal() async throws {
        let test = try Fixture(mode: .local)
        test.failure = .stopAndRestart
        await #expect(throws: Failure.stopAndRestart) {
            try await test.controller.switchToRemote(fromLocalAt: local, location: test.localRoot.path, to: remoteA, confirmed: true)
        }
        let persisted = try test.store.load()
        let saved = try #require(persisted)
        #expect(saved.transition?.step == .checkingRemote)
        test.failure = nil
        test.calls = []
        try await test.controller.resume(saved)
        #expect(test.calls == ["start", "discard", "save:complete"])
        #expect(FileManager.default.fileExists(atPath: test.localRoot.path))
    }

    @Test func restartAfterVerificationResumesTheConfirmedCleanup() async throws {
        let test = try Fixture(mode: .local)
        test.failure = .cleanup
        await #expect(throws: Failure.cleanup) {
            try await test.controller.switchToRemote(fromLocalAt: local, location: test.localRoot.path, to: remoteA, confirmed: true)
        }
        let persisted = try test.store.load()
        let saved = try #require(persisted)
        #expect(saved.transition?.step == .erasingLocal)
        #expect(!FileManager.default.fileExists(atPath: test.localRoot.path))
        test.failure = nil
        test.calls = []
        try await test.controller.resume(saved)
        #expect(test.calls == ["erase", "clear:\(local)", "promote", "save:complete"])
        #expect(try test.store.load() == WorkspaceConnection(mode: .remote(remoteA)))
        #expect(test.serverDisabled)
    }

    @Test func leavingRemoteForLocalPreparesOneFreshWorkspaceAcrossRestart() async throws {
        let test = try Fixture(mode: .remote(remoteA))
        test.failure = .recordLocal
        await #expect(throws: Failure.recordLocal) {
            try await test.controller.leaveRemote(remoteA, for: .local)
        }
        let persisted = try test.store.load()
        let saved = try #require(persisted)
        let id = try #require(saved.transition?.id)
        test.failure = nil
        try await test.controller.resume(saved)
        #expect(test.freshIDs == [id, id])
        #expect(try test.store.load() == WorkspaceConnection(mode: .local))
        #expect(test.calls.filter { $0 == "clear:\(remoteA)" }.count == 2)
        #expect(!test.calls.contains("erase"))
        #expect(FileManager.default.fileExists(atPath: test.localRoot.path))
    }

    @Test func leavingRemoteForRemoteClearsTheOldClientAndKeepsLocalDisabled() async throws {
        let test = try Fixture(mode: .remote(remoteA))
        try await test.controller.leaveRemote(remoteA, for: .remote(remoteB))
        #expect(test.calls == ["save:leavingRemote", "stop", "clear:\(remoteA)", "forget:\(remoteB)", "save:complete"])
        let persisted = try test.store.load()
        let restarted = try #require(persisted)
        #expect(restarted == WorkspaceConnection(mode: .remote(remoteB)))
        try await test.controller.resume(restarted)
        #expect(test.serverDisabled)
        #expect(test.freshIDs.isEmpty)
        #expect(FileManager.default.fileExists(atPath: test.localRoot.path))
    }

    @Test func invalidJournalCannotEraseAnything() async throws {
        let test = try Fixture(mode: .remote(remoteA))
        let invalid = WorkspaceConnection(mode: .remote(remoteA), transition: .init(
            id: UUID(), destination: .remote(remoteB), oldAddress: remoteA,
            localLocation: test.localRoot.path, step: .erasingLocal
        ))
        await #expect(throws: ConnectionChangeError.invalidProgress) { try await test.controller.resume(invalid) }
        #expect(test.calls.isEmpty)
    }

    private enum Failure: Error { case pairing, stopAndRestart, cleanup, recordLocal }

    @MainActor
    private final class Fixture {
        let root = FileManager.default.temporaryDirectory.appending(path: "aides-transition-\(UUID())")
        var localRoot: URL { root.appending(path: "local") }
        var externalFile: URL { root.appending(path: "external-project.txt") }
        var store: WorkspaceConnectionStore { WorkspaceConnectionStore(directory: root.appending(path: "client")) }
        var calls: [String] = []
        var freshIDs: [UUID] = []
        var failure: Failure?
        var serverDisabled = false
        var localHasData = true
        var dataAppearsWhileStopping = false

        init(mode: WorkspaceServerMode) throws {
            try FileManager.default.createDirectory(at: localRoot, withIntermediateDirectories: true)
            try Data("workspace".utf8).write(to: localRoot.appending(path: "aides.sqlite3"))
            try Data("external project".utf8).write(to: externalFile)
            try FileManager.default.createSymbolicLink(at: localRoot.appending(path: "linked"), withDestinationURL: externalFile)
            try store.save(WorkspaceConnection(mode: mode))
        }

        deinit { try? FileManager.default.removeItem(at: root) }

        var controller: WorkspaceTransition {
            WorkspaceTransition(
                save: { state in
                    self.calls.append("save:" + (state.transition?.step.rawValue ?? "complete"))
                    if self.failure == .recordLocal && state.transition == nil { throw Failure.recordLocal }
                    try self.store.save(state)
                },
                hasLocalData: { self.localHasData },
                stopLocal: { _ in
                    self.calls.append("stop")
                    self.serverDisabled = true
                    if self.dataAppearsWhileStopping { self.localHasData = true }
                    if self.failure == .stopAndRestart { throw Failure.stopAndRestart }
                },
                startLocal: {
                    self.calls.append("start")
                    if self.failure == .stopAndRestart { throw Failure.stopAndRestart }
                    self.serverDisabled = false
                },
                verifyRemote: { _, _ in
                    self.calls.append("verify")
                    #expect(self.serverDisabled)
                    if self.failure == .pairing { throw Failure.pairing }
                },
                finalizeRemoteCredential: { _, _ in self.calls.append("promote") },
                eraseLocal: { location in
                    self.calls.append("erase")
                    #expect(self.serverDisabled)
                    #expect(location == self.localRoot.path)
                    if FileManager.default.fileExists(atPath: location) {
                        try FileManager.default.removeItem(at: self.localRoot)
                    }
                    if self.failure == .cleanup { throw Failure.cleanup }
                },
                clearClient: { self.calls.append("clear:" + $0) },
                clearSavedRemoteCredential: { self.calls.append("forget:" + $0) },
                prepareFreshLocal: {
                    self.calls.append("prepare")
                    self.freshIDs.append($0)
                    #expect(self.serverDisabled)
                },
                discardRemoteCredential: { _ in self.calls.append("discard") }
            )
        }
    }
}

@MainActor @Test func contextPanesRequireConnectionAndTurnApprovalStartsEmpty() {
    #expect(TurnOption(UUID(), .instruction, "defaults", "", eligible: false).displayTitle != "defaults")
    #expect(TurnOption(UUID(), .memory, "latest", "", eligible: false).displayTitle != "latest")
    #expect(SettingsPane.memory.requiresConnection)
    #expect(SettingsPane.components.requiresConnection)
    let selection = TurnSelection(revision: 4)
    #expect(selection.approved.isEmpty && selection.documents.isEmpty)
    #expect(!selection.lookup && selection.approvePreference != true)
}
