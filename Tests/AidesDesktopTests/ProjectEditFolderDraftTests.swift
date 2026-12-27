import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

struct ProjectEditFolderDraftTests {
    let project = UUID(), area = UUID(), host = UUID(), requester = UUID()
    func state(_ binding: ProjectEditBinding? = nil, available: Bool = false) -> ProjectEditFolderState {
        .init(project: project, area: area, binding: binding, available: available)
    }

    func selection(_ draft: ProjectEditFolderDraft) throws -> ReadyResource {
        let scope = draft.scope(host: host, project: project, area: area)
        let reply = scope.fields.updating("id", .string(UUID().uuidString)).updating("name", .string("Books"))
            .updating("requester", .string(requester.uuidString)).updating("status", .string("ready"))
        return try ReadyResource(reply, scope: scope, requester: requester)
    }

    @Test(arguments: ProjectEditMode.allCases)
    func firstGrantRequiresExactPickerScope(_ mode: ProjectEditMode) throws {
        var draft = ProjectEditFolderDraft()
        #expect(!draft.dirty && !draft.recursive && draft.mode == .readOnly)
        draft.mode = mode
        draft.recursive = true
        draft.exclusions = "草稿/内部\nprivate"
        #expect(draft.access.includes("weekly/report.md"))
        #expect(!draft.access.includes("草稿/内部/note.md"))
        #expect(draft.change(in: state(), host: host, requester: requester) == nil)
        let resource = try selection(draft)
        #expect(!draft.choose(resource, host: host, project: project, area: area, requester: UUID()) == true)
        #expect(!draft.choose(resource, host: host, project: UUID(), area: area, requester: requester) == true)
        #expect(draft.choose(resource, host: host, project: project, area: area, requester: requester) == true)
        let request = try #require(draft.change(in: state(), host: host, requester: requester))
        #expect(request.ticket == resource.id && request.target == host && request.access?.mode == mode)
        #expect(draft.change(in: state(), host: UUID(), requester: requester) == nil)
        #expect(draft.change(in: state(), host: host, requester: host) == nil)
        draft.recursive = false
        #expect(draft.requiresSelection && draft.selected == nil)
        draft.recursive = true
        #expect(draft.change(in: state(), host: host, requester: requester) == nil)
    }

    @Test func draftNeverRedirectsAfterPeerChangesOrLosingASelection() throws {
        let access = ProjectEditAccess(mode: .direct, recursive: true, operations: [.modify])
        let binding = ProjectEditBinding(revision: UUID(), target: host, folder: "Books", access: access)
        var draft = ProjectEditFolderDraft(binding)
        let active = state(binding, available: true)
        draft.mode = .ask
        let change = try #require(draft.change(in: active, host: host, requester: requester))
        #expect(change.access?.operations == [.modify] && change.previous == binding.revision)
        #expect(draft.change(in: state(), host: host, requester: requester) == nil)
        #expect(draft.change(in: state(binding), host: host, requester: requester) == nil)
        draft.mode = .readOnly
        #expect(draft.change(in: active, host: host, requester: requester)?.access?.operations == [])
        let replacement = try selection(draft)
        #expect(draft.choose(replacement, host: host, project: project, area: area, requester: requester) == true)
        draft.mode = .ask
        #expect(draft.change(in: active, host: host, requester: requester) == nil)
        draft.exclusions = "Drafts\ndrafts"
        #expect(!draft.valid)
        draft.exclusions = "../notes"
        #expect(!draft.valid)
        let revoke = try #require(draft.change(in: state(binding), host: nil, requester: requester, remove: true))
        #expect(revoke.target == host && revoke.previous == binding.revision && revoke.remove)
        #expect(revoke.access == nil && revoke.ticket == nil)
        try ProjectEditFolderDraft.check(state(), project: project, area: area, change: revoke)
        #expect(throws: ServerError.self) {
            try ProjectEditFolderDraft.check(active, project: project, area: area, change: revoke)
        }
    }

    @Test func rejectStaleOrMisdirectedReceipt() throws {
        let access = ProjectEditAccess(mode: .ask, recursive: false)
        let binding = ProjectEditBinding(revision: UUID(), target: host, folder: "Books", access: access)
        let request = ProjectEditFolderChange(area: area, target: host, previous: binding.revision, ticket: nil, access: access)
        let next = ProjectEditBinding(revision: UUID(), target: host, folder: "Books", access: access)
        try ProjectEditFolderDraft.check(state(next, available: true), project: project, area: area, change: request)
        for invalid in [state(binding), state(nil, available: true), state(),
                        state(.init(revision: UUID(), target: UUID(), folder: "Books", access: access))] {
            #expect(throws: ServerError.self) {
                try ProjectEditFolderDraft.check(invalid, project: project, area: area, change: request)
            }
        }
        #expect(throws: ServerError.self) {
            try ProjectEditFolderDraft.check(state(next), project: UUID(), area: area, change: request)
        }
    }

    @Test func oneWayLegacyGrantCanBeReducedOrRevokedWithoutAddingRights() throws {
        for target in [host, UUID()] {
            let access = ProjectEditAccess(mode: .direct, recursive: true, operations: [.create])
            let binding = ProjectEditBinding(revision: UUID(), target: target, folder: "Books", access: access)
            let active = state(binding, available: true)
            try ProjectEditFolderDraft.check(active, project: project, area: area, change: nil)
            var draft = ProjectEditFolderDraft(binding)
            #expect(draft.needsReversibleGrant && draft.pathsValid)
            #expect(!draft.dirty && !draft.valid)
            draft.mode = .ask
            #expect(draft.change(in: active, host: host, requester: requester) == nil)
            #expect(draft.access.operations == [.create])
            let revoke = try #require(draft.change(in: active, host: host, requester: requester, remove: true))
            #expect(revoke.remove && revoke.previous == binding.revision)
            draft.mode = .readOnly
            #expect(!draft.needsReversibleGrant && draft.valid)
            let reduced = try #require(draft.change(in: active, host: host, requester: requester))
            #expect(reduced.access?.mode == .readOnly && reduced.access?.operations == [])
        }
    }
}

extension ProjectEditFolderDraftTests {
    @Test func remoteSelectionIsPinnedAndCannotFallBackToHost() throws {
        let remote = UUID(), other = UUID()
        var draft = ProjectEditFolderDraft()
        draft.target = remote
        draft.mode = .direct
        let resource = try selection(draft)
        #expect(resource.scope.target == remote)
        #expect(!draft.choose(resource, host: host, project: project, area: area,
                              requester: requester, remoteDevices: [other]) == true)
        #expect(draft.choose(resource, host: host, project: project, area: area,
                             requester: requester, remoteDevices: [remote]) == true)
        #expect(draft.change(in: state(), host: host, requester: requester) == nil)
        let request = try #require(draft.change(in: state(), host: host, requester: requester, remoteDevices: [remote]))
        #expect(request.target == remote && request.ticket == resource.id)
        draft.target = other
        draft.target = remote
        #expect(draft.requiresSelection && draft.selected == nil)
        #expect(draft.change(in: state(), host: host, requester: requester, remoteDevices: [remote]) == nil)
    }

    @Test func offlinePeerCanOnlyReduceOrRevokeAnExistingRemoteGrant() throws {
        let remote = UUID()
        let binding = ProjectEditBinding(revision: UUID(), target: remote, folder: "Books",
            access: ProjectEditAccess(mode: .ask, recursive: true, exclusions: ["private"]))
        var draft = ProjectEditFolderDraft(binding)
        #expect(draft.target == remote)
        draft.exclusions = ""
        #expect(draft.needsPicker(host: host))
        #expect(draft.change(in: state(binding, available: true), host: host, requester: requester) == nil)
        draft.exclusions = "private\ndrafts"
        draft.mode = .direct
        #expect(draft.change(in: state(binding, available: true), host: host, requester: requester) == nil)
        draft.mode = .readOnly
        let restricted = try #require(draft.change(in: state(binding), host: host, requester: requester))
        #expect(restricted.target == remote && restricted.previous == binding.revision && restricted.ticket == nil)
        draft.target = host
        #expect(draft.change(in: state(binding, available: true), host: host, requester: requester) == nil)
        let revoked = try #require(draft.change(in: state(binding), host: host, requester: requester, remove: true))
        #expect(revoked.remove && revoked.target == remote && revoked.previous == binding.revision)
    }
}
