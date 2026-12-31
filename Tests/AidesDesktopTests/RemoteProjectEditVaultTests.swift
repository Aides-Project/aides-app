import AidesCore
import Foundation
import Synchronization
import Testing
@testable import AidesDesktop

/// Real bookmarks and directories. Only the keychain is in memory.
final class RemoteProjectEditFixture: Sendable {
    let base = FileManager.default.temporaryDirectory.appending(component: UUID().uuidString)
    var root: URL { base.appending(component: "选定目录", directoryHint: .isDirectory) }
    let workspace = UUID(), target = UUID(), selection = UUID(), project = UUID(), area = UUID()
    let access = ProjectEditAccess(mode: .ask, recursive: true, exclusions: ["private"])
    let keys = Mutex<[String: Data]>([:])

    var scope: RemoteProjectEditVault.Scope {
        .init(workspace: workspace, target: target, support: base, protected: [])
    }

    func vault() -> RemoteProjectEditVault {
        RemoteProjectEditVault(read: { key in self.keys.withLock { $0[key] } },
            write: { value, key in self.keys.withLock { $0[key] = value } },
            delete: { key in self.keys.withLock { $0[key] = nil } })
    }

    func create() throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
    }

    func clean() { try? FileManager.default.removeItem(at: base) }

    func save(_ folder: URL? = nil, pin: ComponentFilePin? = nil) async throws -> String {
        let fields = ResourceScope(target: target, project: project, area: area, previous: nil, access: access).fields
            .updating("requester", .string(UUID().uuidString)).updating("id", .string(selection.uuidString))
            .updating("status", .string("pending"))
        let prompt = try #require(ResourcePrompt(fields, host: target))
        let url = folder ?? root
        return try await vault().save(url, prompt: prompt, expected: pin ?? .choose(url, directory: true), scope: scope)
    }

    func job(area: UUID? = nil, project: UUID? = nil, access: ProjectEditAccess? = nil,
             leaf: String? = nil, target: UUID? = nil, workspace: UUID? = nil) -> RemoteEditJob {
        .init(id: UUID(), workspace: workspace ?? self.workspace, area: area ?? self.area,
              project: project ?? self.project, requester: UUID(), selection: selection,
              binding: .init(revision: UUID(), target: target ?? self.target, folder: leaf ?? root.lastPathComponent,
                             access: access ?? self.access), payload: Data("{}".utf8))
    }
}

struct RemoteProjectEditVaultTests {
    @Test func localIdentityAndScopeSurviveRestartWithoutFollowingAReplacement() async throws {
        let f = RemoteProjectEditFixture()
        try f.create()
        defer { f.clean() }
        let name = try await f.save()
        #expect(name == f.root.lastPathComponent)
        let vault = f.vault()
        let inventory = try await vault.inventory(f.scope)
        #expect(inventory.known == [f.selection] && inventory.available == inventory.known)
        let read = ProjectEditAccess(mode: .readOnly, recursive: false, exclusions: ["private"])
        let lease = try await vault.lease(f.job(access: read), scope: f.scope)
        #expect(lease.request.access == f.access)
        #expect(lease.request.job.binding.access == read)
        #expect(lease.request.root.root.path == f.root.path)
        let attributes = try FileManager.default.attributesOfItem(atPath: lease.request.directory.path)
        #expect(attributes[.posixPermissions] as? Int == 0o700)
        lease.close()
        for job in [f.job(area: UUID()), f.job(project: UUID()), f.job(target: UUID()), f.job(workspace: UUID()),
                    f.job(leaf: "other"), f.job(access: .init(mode: .ask, recursive: false)),
                    f.job(access: .init(mode: .direct, recursive: true, exclusions: ["private"]))] {
            await #expect(throws: (any Error).self) { try await vault.lease(job, scope: f.scope) }
        }
        try FileManager.default.moveItem(at: f.root, to: f.base.appending(component: "moved"))
        try f.create()
        let replaced = try await vault.inventory(f.scope)
        #expect(replaced.known == [f.selection] && replaced.available.isEmpty)
        await #expect(throws: (any Error).self) { try await vault.lease(f.job(), scope: f.scope) }
        await #expect(throws: (any Error).self) { try await f.save() }
        await #expect(throws: (any Error).self) { try await vault.revoke([UUID()], from: inventory, scope: f.scope) }
        let other = RemoteProjectEditVault.Scope(workspace: f.workspace, target: UUID(), support: f.base, protected: [])
        await #expect(throws: (any Error).self) {
            try await vault.revoke([f.selection], from: inventory, scope: other)
        }
        #expect(try await vault.inventory(f.scope).known == [f.selection])
        try await vault.revoke([f.selection], from: inventory, scope: f.scope)
        #expect(try await vault.inventory(f.scope).known.isEmpty)
        #expect(f.keys.withLock { $0[f.scope.account(f.selection)] == nil })
        await #expect(throws: (any Error).self) { try await f.save(pin: lease.request.root) }
    }

    @Test func rejectPrivateFolderAncestorLinkedRootAndLinkedJournal() async throws {
        let f = RemoteProjectEditFixture()
        try f.create()
        defer { f.clean() }
        let link = f.base.appending(component: "linked")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: f.root)
        for folder in [f.base, link] {
            await #expect(throws: (any Error).self) { try await f.save(folder) }
        }
        try FileManager.default.createSymbolicLink(at: f.base.appending(component: "Aides Desktop"), withDestinationURL: f.root)
        #expect(throws: (any Error).self) { try f.scope.directory() }
        #expect(try FileManager.default.contentsOfDirectory(atPath: f.root.path).isEmpty)
    }
}
