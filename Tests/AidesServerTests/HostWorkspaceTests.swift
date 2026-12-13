import AidesCore
import Darwin
import Foundation
import Testing
import Vapor
@testable import AidesServer

@Suite struct HostWorkspaceTests {
    @Test func detectsConfigurationAndPairingsBeforeAnyChatMessage() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let workspace = HostWorkspace(directory: fixture.directory)
        #expect(!workspace.containsUserData(ignoringLocalDevice: nil))
        #expect(!fixture.exists("aides.sqlite3"))

        let device = PairedDevice(name: "This Mac")
        var initial = ServerState()
        initial.app.devices = [device]
        initial.tokenOwners = ["fixture-device-token": device.id]
        let store = try StateStore(directory: fixture.directory, defaultState: initial)
        let loaded = try StateStore<ServerState>.readExisting(directory: fixture.directory)
        let saved = try #require(loaded)
        #expect(!saved.containsUserData(ignoringLocalDevice: device.id))
        #expect(!workspace.containsUserData(ignoringLocalDevice: device.id))
        #expect(workspace.containsUserData(ignoringLocalDevice: nil))

        try await store.update { state in
            state.app.settings.preference = "Fixture preference"
        }
        #expect(workspace.containsUserData(ignoringLocalDevice: device.id))
    }

    @Test func anEmptyAreaCountsAsUserData() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let store = try StateStore(directory: fixture.directory, defaultState: ServerState())
        let workspace = HostWorkspace(directory: fixture.directory)
        #expect(!workspace.containsUserData(ignoringLocalDevice: nil))
        try await store.update { state in
            state.app.areas.append(Area(name: "Personal", icon: .folder, sortOrder: 0))
        }
        #expect(workspace.containsUserData(ignoringLocalDevice: nil))
    }

    @Test func eraseRemovesManagedDataAndLeavesExternalProjectsAndSymlinkTargets() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let workspace = HostWorkspace(directory: fixture.directory)
        let external = fixture.root.appending(path: "external", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: external, withIntermediateDirectories: true)
        let original = external.appending(path: "notes.txt")
        try Data("keep me".utf8).write(to: original)
        var state = ServerState()
        state.app.projects.append(Project(name: "External project", directory: external.path))
        let store = try StateStore(directory: fixture.directory, defaultState: state)
        await #expect(!store.snapshot().app.projects.isEmpty)
        try fixture.write("Components/library/component.json")
        try fixture.write("Context/Libraries/document")
        try fixture.write("Toolkit/configuration")
        try fixture.write("credentials/provider-key")
        try fixture.write("chatgpt/profile.json")
        try fixture.write("invites/pairing-code")
        try fixture.write("Logs/server.log")
        try fixture.write("Projects/managed-project/notes.txt")
        let link = fixture.directory.appending(path: "Projects/managed-project/external")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: external)

        try workspace.erase()
        try workspace.erase()
        #expect(!fixture.exists("aides.sqlite3"))
        for folder in ["Components", "Context", "Toolkit", "credentials", "chatgpt", "invites", "Logs", "Projects"] {
            #expect(!fixture.exists(folder))
        }
        #expect(try String(contentsOf: original, encoding: .utf8) == "keep me")
    }

    @Test func eraseRefusesToTouchAnActiveWorkspaceAndTreatsUnreadableStateAsUserData() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let host = try Host(environment: ["AIDES_DATA_DIR": fixture.directory.path])
        let lock = try host.acquireProcessLock()
        defer { close(lock) }
        try fixture.write("aides.sqlite3")
        try fixture.write("credentials/key")
        let workspace = HostWorkspace(directory: fixture.directory)
        #expect(workspace.containsUserData(ignoringLocalDevice: nil))
        #expect(throws: StorageError.self) { try workspace.verifyStopped() }
        #expect(throws: StorageError.self) { try workspace.erase() }
        #expect(fixture.exists("aides.sqlite3"))
        #expect(fixture.exists("credentials/key"))
    }

    @Test func serverCanBuildTheFullRouteTreeAtStartup() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let host = try Host(environment: ["AIDES_DATA_DIR": fixture.directory.path])
        let app = try await Application.make(.testing)
        do {
            let service = try await AidesService(host: host)
            configureRoutes(app, service: service)
            let request = Request(
                application: app, method: .GET, url: "/api/v1/health", on: app.eventLoopGroup.next()
            )
            let response = try await app.responder.current.respond(to: request).get()
            #expect(response.status == .ok)
        } catch {
            try? await app.asyncShutdown()
            throw error
        }
        try await app.asyncShutdown()
    }

    private struct Fixture {
        let root: URL
        let directory: URL

        init() throws {
            root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
            directory = root.appending(path: "workspace", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(
                at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
            )
        }

        func cleanup() { try? FileManager.default.removeItem(at: root) }

        func exists(_ path: String) -> Bool {
            FileManager.default.fileExists(atPath: directory.appending(path: path).path)
        }

        func write(_ path: String) throws {
            let file = directory.appending(path: path)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("fixture data".utf8).write(to: file)
        }
    }
}
