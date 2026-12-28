import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct HomeStorageTests {
    @Test func protectedStatePreservesTheOriginalEditAuthorityAndRejectsAMissingLedger() throws {
        for editing in [false, true] {
            var state = ServerState.newWorkspace()
            if editing {
                state.editRevisions = [UUID(): UUID()]
                state.schemaVersion = ServerState.componentEditSchema
            }
            let baseline = state.schemaVersion
            let plain = try AppJSON.decoder().decode(ServerState.self, from: state.workspaceSnapshot())
            #expect(plain.schemaVersion == baseline)
            state.homeAgent = .init(workspace: try #require(state.workspaceID))
            state.homeAgent?.settings.enabled = false
            let data = try state.workspaceSnapshot()
            let rows = try state.workspaceRows()
            #expect(try ServerState.migrate(data, rows: rows) == nil)
            var protected = try AppJSON.decoder().decode(ServerState.self, from: data)
            #expect(protected.schemaVersion > ServerState.componentEditSchema)
            var missing = protected
            missing.homeAgent = nil
            #expect(throws: StorageError.self) { try missing.restoreRows(rows) }
            try protected.restoreRows(rows)
            #expect(protected.schemaVersion == baseline && protected.editRevisions == state.editRevisions)
            #expect(protected.homeAgent?.settings.enabled == false)
        }
    }

    @Test func oldHostCannotDiscardThePausedLedgerOrItsSignedLink() async throws {
        let f = try await HomeLinksTests.Fixture()
        defer { f.approval.base.cleanup() }
        _ = try await f.service.linkHomeEvent(.init(target: f.target, change: .link(f.selected.source)), device: f.owner)
        var question = HomeAgentAction(workspaceID: f.target.workspace, action: .ask)
        question.conversationID = UUID()
        question.question = "Are there any pending decisions?"
        let asked = try await f.service.homeAction(question, device: f.owner)
        var stop = HomeAgentAction(workspaceID: f.target.workspace, action: .settings)
        stop.settings = asked.settings
        stop.settings?.enabled = false
        _ = try await f.service.homeAction(stop, device: f.owner)
        let root = f.approval.base.root
        let before = await f.service.store.snapshot()
        let link = try #require(before.homeEventLinks?[f.target.task])
        try #require(before.homeAgent?.conversations.first?.value.id == question.conversationID)
        if let binary = ProcessInfo.processInfo.environment["AIDES_HOME_LEGACY_HOST"] {
            // The previous host correctly rejects a /var or /tmp symlink
            // before trying SQLite. Give it the physical private test path.
            let path = try #require(realpath(f.service.host.directory.path, nil))
            defer { free(path) }
            let old = Process()
            old.executableURL = URL(fileURLWithPath: binary).standardizedFileURL
            old.arguments = ["workspace-identity", "inspect"]
            old.environment = ["PATH": "/usr/bin:/bin", "TMPDIR": root.path, "HOME": root.path,
                "CFFIXED_USER_HOME": root.path, "AIDES_DATA_DIR": String(cString: path),
                "AIDES_MODEL_CACHE_DIR": root.appending(path: "weights").path]
            let output = Pipe()
            old.standardError = output
            try old.run()
            old.waitUntilExit()
            let reason = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            #expect(old.terminationStatus != 0)
            #expect(reason.contains("Update Aides"), "Prior host inspection: \(reason.prefix(200))")
        }
        let restarted = try await AidesService(host: f.service.host)
        let after = await restarted.store.snapshot()
        #expect(after.homeAgent?.settings.enabled == false)
        #expect(after.homeAgent?.conversations == before.homeAgent?.conversations)
        #expect(after.homeEventLinks?[f.target.task]?.id == link.id)
        #expect(after.homeEventLinks?[f.target.task]?.digest == link.digest)
        #expect(try await restarted.homeSnapshot(f.owner).conversations.isEmpty)
    }
}
