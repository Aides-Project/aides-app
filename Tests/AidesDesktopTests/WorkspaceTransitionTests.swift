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
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        let other = UUID()
        var events = [String]()
        var rejected = false
        var busy = false
        var failedRemoval = false
        var diskFull = false
        var swapped = false
        init() throws {
            item = SavedWorkspace(identity:.init(id:UUID(),path:root.path,volume:1,directory:2,database:3),
                                  name:"Local",owner:"Mac",lastUsed:.now,account:UUID())
            current = WorkspaceConnection(mode:.local,workspaceID:item.id,account:item.account,active:item)
            store = WorkspaceConnectionStore(directory:root)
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
                return self.item.identity
            },stop:{ _ in
                if self.busy { throw ConnectionChangeError.invalidProgress }
                self.events.append("stop")
            },start:{ old,id in
                self.events.append("start")
                return old ?? SavedWorkspace(identity:.init(id:UUID(),path:"/fresh",volume:1,directory:4,database:5),
                                             name:"Fresh",owner:"Mac",lastUsed:.now,account:id)
            },verify:{ _,_ in
                self.events.append("verify")
                if self.rejected { throw ConnectionChangeError.enterPairingCode }
                return self.other
            },discard:{ _ in self.events.append("discard") },erase:{ _ in
                self.events.append("erase")
                if self.failedRemoval { throw ConnectionChangeError.invalidProgress }
            })
        }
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
    #expect(SettingsPane.components.requiresConnection)
    let selection = TurnSelection(revision: 4)
    #expect(selection.approved.isEmpty && selection.documents.isEmpty)
    #expect(!selection.lookup && selection.approvePreference != true)
}
