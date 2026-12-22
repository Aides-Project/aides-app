import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct WorkspaceTransitionTests {
    private let local = "http://127.0.0.1:8317"
    private let remoteA = "https://a.example.test"
    private let remoteB = "https://b.example.test"

    @MainActor final class Fixture {
        var current: WorkspaceConnection
        let item: SavedWorkspace
        let store: WorkspaceConnectionStore
        // /var is a symlink on macOS. Use the same no-symlink path policy as the host tests.
        let root = URL(fileURLWithPath:"/private/tmp").appending(path:"aides-transition-" + UUID().uuidString)
        var inspected: WorkspaceIdentity?
        var afterStop: WorkspaceIdentity?
        let other = UUID()
        var events = [String]()
        var rejected = false
        var busy = false
        var startFailure: ConnectionChangeError?
        var failedRemoval = false
        var diskFull = false
        var swapped = false
        init(volumeUUID: UUID? = nil, managed: Bool = false) throws {
            let path = managed ? root.appending(path:"Aides").path : root.path
            item = SavedWorkspace(identity:.init(id:UUID(),path:path,volume:1,directory:2,database:3,volumeUUID:volumeUUID),
                                  name:"Local",owner:"Mac",lastUsed:.now,account:UUID())
            current = WorkspaceConnection(mode:.local,workspaceID:item.id,account:item.account,active:item)
            store = WorkspaceConnectionStore(directory:root.appending(path:"Aides Desktop"))
            try store.save(current)
        }
        func clean() { try? FileManager.default.removeItem(at:root) }
        var controller: WorkspaceTransition {
            WorkspaceTransition(save:{ next in
                if self.diskFull && !next.mode.isLocal { throw CocoaError(.fileWriteOutOfSpace) }
                try self.store.save(next)
                self.current = next
            },inspect:{ _,_ in
                if self.swapped { throw ConnectionChangeError.invalidProgress }
                return self.inspected ?? self.item.identity
            },stop:{ _ in
                if self.busy { throw ConnectionChangeError.localServiceStopFailed }
                self.events.append("stop")
                if let next = self.afterStop { self.inspected = next }
            },start:{ old,id in
                self.events.append("start")
                if let failure = self.startFailure { throw failure }
                return old ?? SavedWorkspace(identity:.init(id:UUID(),path:"/fresh",volume:1,directory:4,database:5),
                                             name:"Fresh",owner:"Mac",lastUsed:.now,account:id)
            },verify:{ _,_ in
                self.events.append("verify")
                if self.rejected { throw ConnectionChangeError.enterPairingCode }
                return self.other
            },discard:{ _ in self.events.append("discard") },erase:{ _ in
                self.events.append("erase")
                if self.failedRemoval { throw ConnectionChangeError.invalidProgress }
            },store:store)
        }
    }

    @Test func legacyManagedWorkspaceOpensAndPairsAfterDeviceRenumbering() async throws {
        let t = try Fixture(managed:true)
        defer { t.clean() }
        let before = try #require(try t.store.load()?.active)
        #expect(before.identity.volumeUUID == nil)
        let fd = open(t.root.path,O_RDONLY | O_DIRECTORY)
        defer { close(fd) }
        var info = stat()
        try #require(fstat(fd,&info) == 0)
        let uuid = try #require(WorkspaceIdentity.persistentVolumeID(of:fd))
        let disk = WorkspaceIdentity(id:before.id,path:before.identity.path,volume:info.st_dev,directory:2,database:3,volumeUUID:uuid)
        t.inspected = disk
        let opened = try await t.controller.checked(before,"inspect",stage:"startup")
        #expect(opened.identity == disk && opened.account == before.account)
        #expect(opened.owner == before.owner && opened.name == before.name)
        // A failed startup may have left the old record on disk. Pairing must
        // revalidate it independently before doing anything to the server.
        try await t.controller.switchRemote(t.current,from:local,to:remoteA)
        let saved = try #require(try t.store.load()?.saved.first)
        #expect(saved.identity == disk && saved.account == before.account)
        #expect(t.events == ["stop","verify"])
        t.inspected = .init(id:before.id,path:disk.path,volume:42,directory:2,database:3,volumeUUID:uuid)
        try await t.controller.restore(t.current,item:saved)
        #expect(try t.store.load()?.active?.identity == t.inspected)
    }

    @Test(arguments:["id","path","directory","database","differentVolume","missingUUID","unanchored","legacyMount","reusedDevice"])
    func failedPreflightNeverConsumesCode(_ change: String) async throws {
        let managed = change == "legacyMount" || change == "reusedDevice"
        let legacy = change == "unanchored" || managed
        let uuid = UUID()
        let t = try Fixture(volumeUUID:legacy ? nil : uuid,managed:managed)
        defer { t.clean() }
        let old = t.item.identity
        t.inspected = .init(id:change == "id" ? UUID() : old.id,
                            path:change == "path" ? old.path + "-other" : old.path,
                            volume:["differentVolume","reusedDevice"].contains(change) ? old.volume : 9,
                            directory:change == "directory" ? 20 : old.directory,
                            database:change == "database" ? 30 : old.database,
                            volumeUUID:change == "missingUUID" ? nil : (change == "differentVolume" ? UUID() : uuid))
        let error: ConnectionChangeError = ["id","path","directory","database"].contains(change) ? .workspaceChanged : .volumeChanged
        await #expect(throws:error) {
            try await t.controller.switchRemote(t.current,from:local,to:remoteA)
        }
        #expect(t.events.isEmpty)
        #expect(try t.store.load()?.active == t.item)
        #expect(t.current.transition == nil)
    }

    @Test func remountDuringStopAbortsBeforePairing() async throws {
        let t = try Fixture(volumeUUID:UUID())
        defer { t.clean() }
        let old = t.item.identity
        t.afterStop = .init(id:old.id,path:old.path,volume:9,directory:2,database:3,volumeUUID:old.volumeUUID)
        await #expect(throws:ConnectionChangeError.invalidProgress) {
            try await t.controller.switchRemote(t.current,from:local,to:remoteA,choice:.delete(old))
        }
        #expect(t.events == ["stop","start","discard"])
        #expect(t.current.transition == nil && t.current.active?.identity == t.afterStop)
    }

    @Test func remountCannotTransferDeletionConsent() async throws {
        let uuid = UUID()
        let t = try Fixture(volumeUUID:uuid)
        defer { t.clean() }
        let old = t.item.identity
        let current = WorkspaceIdentity(id:old.id,path:old.path,volume:9,directory:2,database:3,volumeUUID:uuid)
        t.inspected = current
        await #expect(throws:ConnectionChangeError.confirmationRequired) {
            try await t.controller.switchRemote(t.current,from:local,to:remoteA,choice:.delete(old))
        }
        #expect(t.events.isEmpty && t.current.active?.identity == current)
        try await t.controller.switchRemote(t.current,from:local,to:remoteA)
        t.inspected = old
        await #expect(throws:ConnectionChangeError.confirmationRequired) {
            try await t.controller.remove(t.current,confirmed:current)
        }
        #expect(t.current.saved.first?.identity == old && t.current.pendingRemoval == nil)
        #expect(!t.events.contains("erase"))
    }

    @Test func interruptedSwitchReopensRenumberedVolumeWithoutReplayingDeletion() async throws {
        let uuid = UUID()
        let t = try Fixture(volumeUUID:uuid)
        defer { t.clean() }
        let old = t.item.identity
        t.current.transition = .init(id:UUID(),destination:.remote(remoteA),oldAddress:local,
                                     localLocation:old.path,step:.verifying,original:t.item,deletionConsent:old)
        try t.store.save(t.current)
        t.inspected = .init(id:old.id,path:old.path,volume:9,directory:2,database:3,volumeUUID:uuid)
        try await t.controller.resume(try #require(try t.store.load()))
        #expect(t.current.transition == nil && t.current.active?.identity == t.inspected)
        #expect(t.events == ["start","discard"])
    }

    @Test func keepRestartRestore() async throws {
        let t = try Fixture()
        defer { t.clean() }
        try await t.controller.switchRemote(t.current,from:local,to:remoteA)
        let saved = try #require(try t.store.load())
        #expect(saved.saved.first?.identity == t.item.identity && t.events == ["stop","verify"])
        try await t.controller.restore(saved,item:saved.saved.first)
        #expect(t.current.active?.id == t.item.id && t.current.saved.isEmpty)
        #expect(t.current.account == t.item.account && !t.events.contains("erase"))
    }

    @Test(arguments:["stop","pair","swap","storage"])
    func failureCannotErase(_ cause:String) async throws {
        let t = try Fixture()
        defer { t.clean() }
        t.busy = cause == "stop"
        t.rejected = cause == "pair"
        t.swapped = cause == "swap"
        t.diskFull = cause == "storage"
        await #expect(throws:(any Error).self) {
            try await t.controller.switchRemote(t.current,from:local,to:remoteA,choice:.delete(t.item.identity))
        }
        #expect(!t.events.contains("erase") && t.current.active == t.item && t.current.transition == nil)
    }

    @Test(arguments:["stop","pair"])
    func failedRollbackKeepsBothErrorsAndRetryOnlyRestoresLocal(_ stage: String) async throws {
        let t = try Fixture()
        defer { t.clean() }
        let original = t.current
        t.busy = stage == "stop"
        t.rejected = stage == "pair"
        t.startFailure = .localServiceStillStarting
        let first: ConnectionChangeError = t.busy ? .localServiceStopFailed : .enterPairingCode
        do {
            try await t.controller.switchRemote(original,from:local,to:remoteA,choice:.delete(t.item.identity))
            Issue.record("The simulated server switch must fail")
        } catch let failure as WorkspaceRecoveryError {
            #expect(failure.original as? ConnectionChangeError == first)
            #expect(failure.recovery as? ConnectionChangeError == .localServiceStillStarting)
            #expect(failure.localizedDescription.hasPrefix(L10n.error(first.localizedDescription)))
            #expect(failure.localizedDescription.hasSuffix(L10n.error(ConnectionChangeError.localServiceStillStarting.localizedDescription)))
        }
        #expect(t.events == (t.busy ? ["start"] : ["stop","verify","start"]))
        let journal = try #require(try t.store.load())
        #expect(journal.mode.isLocal && journal.transition?.step == .verifying)
        #expect(journal.transition?.deletionConsent == t.item.identity && journal.pendingRemoval == nil)

        t.events.removeAll()
        t.startFailure = .localServiceSigning
        await #expect(throws:ConnectionChangeError.localServiceSigning) { try await t.controller.resume(journal) }
        #expect(try t.store.load() == journal)
        t.startFailure = nil
        try await t.controller.resume(try #require(try t.store.load()))
        #expect(t.events == ["start","start","discard"])
        #expect(try t.store.load() == original)
    }

    @Test func failedRestorePreservesStartAndCleanupErrors() async throws {
        let t = try Fixture()
        defer { t.clean() }
        try await t.controller.switchRemote(t.current,from:local,to:remoteA)
        let remote = t.current
        t.startFailure = .localServiceUnloaded
        t.busy = true
        do {
            try await t.controller.restore(remote,item:remote.saved.first)
            Issue.record("The simulated restore must fail")
        } catch let failure as WorkspaceRecoveryError {
            #expect(failure.original as? ConnectionChangeError == .localServiceUnloaded)
            #expect(failure.recovery as? ConnectionChangeError == .localServiceStopFailed)
        }
        #expect(t.current.transition?.step == .restoring)
        t.busy = false
        try await t.controller.resume(try #require(try t.store.load()))
        #expect(t.current == remote && !t.events.contains("erase"))
    }

    @Test func interruptedDeletionRequiresReview() async throws {
        let t = try Fixture()
        defer { t.clean() }
        t.failedRemoval = true
        await #expect(throws:(any Error).self) {
            try await t.controller.switchRemote(t.current,from:local,to:remoteA,choice:.delete(t.item.identity))
        }
        try await t.controller.resume(try #require(try t.store.load()))
        #expect(t.current.pendingRemoval?.id == t.item.id && t.events == ["stop","verify","erase"])
        t.swapped = true
        await #expect(throws:(any Error).self) { try await t.controller.remove(t.current,confirmed:t.item.identity) }
        #expect(t.events.last == "erase" && t.events.count == 3)
    }

    @Test func independentRemovalAndFreshCreation() async throws {
        let t = try Fixture()
        defer { t.clean() }
        try await t.controller.switchRemote(t.current,from:local,to:remoteA)
        let remoteAccount = t.current.account
        try await t.controller.remove(t.current,confirmed:t.item.identity)
        #expect(t.current.account == remoteAccount && t.current.saved.isEmpty && t.events.contains("erase"))
        try await t.controller.restore(t.current,item:nil)
        #expect(t.current.active?.id != t.item.id)
    }

    @Test func journalCannotTransferConsentOrOverwriteAnActiveRecord() async throws {
        let t = try Fixture()
        defer { t.clean() }
        let lock = try t.store.lock()
        defer { close(lock) }
        #expect(throws:ConnectionChangeError.invalidProgress) { try t.store.lock() }
        var duplicate = t.current
        duplicate.retained = [t.item]
        #expect(throws:ConnectionChangeError.invalidProgress) { try t.store.save(duplicate) }
        var interrupted = t.current
        interrupted.transition = .init(id:UUID(),destination:.remote(remoteB),oldAddress:local,localLocation:t.root.path,
                                        step:.verifying,original:t.item,deletionConsent:t.item.identity)
        try t.store.save(interrupted)
        struct Old: Decodable {
            enum Step: String, Decodable { case checkingRemote, erasingLocal, leavingRemote }
            struct Transition: Decodable { let step:Step }
            let transition:Transition?
        }
        let encoded = try JSONEncoder().encode(interrupted)
        #expect(throws:(any Error).self) { try JSONDecoder().decode(Old.self,from:encoded) }
        try await t.controller.resume(try #require(try t.store.load()))
        #expect(t.events == ["start","discard"] && t.current.transition == nil)
        try await t.controller.switchRemote(t.current,from:local,to:remoteA)
        let restored = t.current
        interrupted = restored
        interrupted.transition = .init(id:UUID(),destination:.local,oldAddress:remoteA,localLocation:t.root.path,step:.restoring,restore:t.item)
        try t.store.save(interrupted)
        try await t.controller.resume(try #require(try t.store.load()))
        #expect(t.current == restored && !t.events.contains("erase"))
        t.swapped = true
        await #expect(throws:(any Error).self) { try await t.controller.restore(restored,item:restored.saved.first) }
        #expect(t.current == restored)
    }

    @Test func remoteFailureAndLegacyRecords() async throws {
        let t = try Fixture()
        defer { t.clean() }
        try await t.controller.switchRemote(t.current,from:local,to:remoteA)
        let before = t.current
        t.rejected = true
        await #expect(throws:(any Error).self) { try await t.controller.switchRemote(before,from:remoteA,to:remoteB) }
        #expect(t.current == before)
        for step in [WorkspaceConnection.Transition.Step.checkingRemote,.leavingRemote,.erasingLocal] {
            let leaving = step == .leavingRemote
            let old = WorkspaceConnection(mode:leaving ? .remote(remoteA) : .local,transition:.init(
                id:UUID(),destination:.remote(remoteB),oldAddress:leaving ? remoteA : local,localLocation:t.root.path,step:step))
            if step == .erasingLocal {
                await #expect(throws:ConnectionChangeError.legacyRemoval) { try await t.controller.resume(old) }
            } else { try await t.controller.resume(old) }
        }
        #expect(!t.events.contains("erase"))
    }
}

@MainActor @Test func contextPanesRequireConnectionAndTurnApprovalStartsEmpty() {
    #expect(TurnOption(UUID(), .instruction, "defaults", "", eligible: false).displayTitle != "defaults")
    #expect(TurnOption(UUID(), .memory, "latest", "", eligible: false).displayTitle != "latest")
    #expect(SettingsPane.memory.requiresConnection)
    #expect(!SettingsPane.allCases.contains { $0.icon == "square.stack.3d.up" })
    let selection = TurnSelection(revision: 4)
    #expect(selection.approved.isEmpty && selection.documents.isEmpty)
    #expect(!selection.lookup && selection.approvePreference != true)
}
