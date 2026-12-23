import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct AppleNotesAdapterTests {
    private final class Picker: NotesFolderPicker {
        var chosen = false
        var cancelOnChoose = false
        var cancelled = false
        func choose(_ options: [NotesSource], expires: Date) async throws -> Int {
            if cancelOnChoose { throw AppleFailure.cancelled }
            chosen = true
            return 0
        }
        func cancel() { cancelled = true }
    }

    private func request(_ f: NotesFixture, _ actions: [String], revoked: Bool = false) -> AppleSourceRequest {
        AppleSourceRequest(invocation: f.call("selectSource", ["actions": .array(actions.map(ComponentJSON.string))]),
                           actions: actions, expires: .now.addingTimeInterval(30)) {
            if revoked { throw AppleFailure.revoked }
        }
    }

    @Test func checksActionDependenciesAndNeverPromptsForInvalidRequests() async throws {
        let f = NotesFixture()
        let picker = Picker()
        let adapter = AppleNotesAdapter(picker: picker, authorize: { _ in Issue.record("unexpected prompt"); throw AppleFailure.invalid },
            sources: { _, _ in throw AppleFailure.invalid }, handles: { _ in throw AppleFailure.invalid })
        for actions in [[], ["read"], ["update"], ["get"], ["open"], ["append", "list"], ["list", "list"]] {
            await #expect(throws: AppleFailure.invalid) { try await adapter.selectSource(request(f, actions)) }
        }
        await #expect(throws: AppleFailure.revoked) {
            try await adapter.selectSource(request(f, ["list"], revoked: true))
        }
        #expect(!picker.chosen)
        adapter.disconnect()
        #expect(picker.cancelled)
    }

    @Test func cancelDenyRenameAndAmbiguityCannotIssueHandles() async throws {
        let f = NotesFixture()
        for variant in ["cancel", "deny", "rename", "ambiguous"] {
            let picker = Picker()
            picker.cancelOnChoose = variant == "cancel"
            let m = NotesEvents()
            m.siblings = variant == "ambiguous"
            let adapter = AppleNotesAdapter(picker: picker, authorize: { _ in
                AppleServiceStatus(profile: "apple.notes", access: variant == "deny" ? .denied : .authorized,
                                    operations: ["list"])
            }, sources: { _, actions in
                if picker.chosen && variant == "rename" { m.folderName = "Changed" }
                return try NotesSource.enumerate(m.session("selection"), actions: actions, project: f.project)
            }, handles: { _ in Issue.record("unexpected key access"); throw AppleFailure.revoked })
            let error: AppleFailure = switch variant {
            case "cancel": .cancelled
            case "deny": .unauthorized
            case "rename": .revoked
            default: .conflict
            }
            await #expect(throws: error) { try await adapter.selectSource(request(f, ["list"])) }
            #expect(m.contentReads == 0 && m.sideEffects == 0)
        }
    }

    @Test func selectedFolderAndActorStayPinnedAcrossCalls() async throws {
        let f = NotesFixture(), m = NotesEvents()
        let picker = Picker()
        let adapter = AppleNotesAdapter(picker: picker, authorize: { _ in
            AppleServiceStatus(profile: "apple.notes", access: .authorized, operations: ["create"])
        }, sources: { _, actions in
            try NotesSource.enumerate(m.session("selection"), actions: actions, project: f.project)
        }, handles: { _ in f.handles })
        let chosen = try await adapter.selectSource(request(f, ["create"]))
        #expect(chosen.label.contains("Work › Plans"))
        let call = f.call("create", ["text": .string("Synthetic")], resource: chosen.resourceID)
        #expect(try f.handles.scope(call).folders == ["root"])
        let invalid = f.call("create", ["text": .string("Synthetic")], resource: chosen.resourceID, otherGeneration: true)
        let session = AppleServiceRequest(invocation: invalid, expires: .now.addingTimeInterval(5), validate: {})
        await #expect(throws: AppleFailure.revoked) { try await adapter.execute(session) }
        #expect(m.contentReads == 0 && m.sideEffects == 0)
    }

    @Test func nativePanelNeverAppearsForExpiredRequests() async throws {
        let panel = NotesPanel()
        await #expect(throws: AppleFailure.timeout) { try await panel.choose([], expires: .distantPast) }
        #expect(L10n.lookup("Choose a Notes folder", language: .simplifiedChinese) == "选择备忘录文件夹")
        #expect(L10n.lookup("Choose a Notes folder", language: .english) == "Choose a Notes folder")
    }
}
