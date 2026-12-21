import AidesCore
import Darwin
import Foundation
import Testing
import Vapor
@testable import AidesServer

@Suite struct HostWorkspaceTests {
    @Test func proofBindsPinnedVolumeAndRejectsDatabaseReplacement() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        var state = ServerState()
        state.workspaceID = UUID()
        _ = try StateStore(directory:fixture.directory,defaultState:state)
        let workspace = HostWorkspace(directory:fixture.directory)
        let before = try workspace.identity(stopped:true)
        let uuid = try #require(before.volumeUUID)
        let values = try fixture.directory.resourceValues(forKeys:[.volumeUUIDStringKey])
        #expect(uuid.uuidString == values.volumeUUIDString)
        for wrong in [nil, UUID()] as [UUID?] {
            let other = WorkspaceIdentity(id:before.id,path:before.path,volume:before.volume,
                                          directory:before.directory,database:before.database,volumeUUID:wrong)
            #expect(throws:StorageError.self) { try workspace.erase(matching:other.proof) }
        }
        let file = fixture.directory.appending(path:"aides.sqlite3")
        let copy = fixture.root.appending(path:"duplicate.sqlite3")
        try FileManager.default.copyItem(at:file,to:copy)
        try #require(rename(copy.path,file.path) == 0)
        let after = try workspace.identity(stopped:true)
        #expect(after.id == before.id && after.volumeUUID == uuid && after.database != before.database)
        #expect(throws:StorageError.self) { try workspace.erase(matching:before.proof) }
        #expect(fixture.exists("aides.sqlite3"))
    }

    @Test(arguments:["empty","settings","paired","data"])
    func sealedDatabaseReopensInPlace(_ kind:String) throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let id = UUID(), component = UUID()
        let device = PairedDevice(name:"Workspace client")
        let project = Project(name:"Review")
        let note = ContextNote(scope:.global,value:"Synthetic memory")
        var state = ServerState()
        state.workspaceID = id
        if kind == "settings" { state.app.settings.preference = "Configured" }
        if kind == "paired" {
            state.app.devices = [device]
            state.tokenOwners = ["fixture":device.id]
        }
        if kind == "data" {
            var chat = Chat(title:"History",role:.task,projectID:project.id)
            chat.messages = [Message("Saved message",role:.user)]
            state.app.chats = [chat]
            state.app.projects = [project]
            state.context.notes[note.id] = note
            state.components.settings[component] = .object(["language":.string("zh-Hans")])
        }
        _ = try StateStore(directory:fixture.directory,defaultState:state)
        let workspace = HostWorkspace(directory:fixture.directory)
        let proof = try workspace.identity(stopped:true,idle:true)
        #expect(proof.id == id)
        #expect(try workspace.residue() == "database")
        #expect(workspace.containsUserData(ignoringLocalDevice:nil) == (kind != "empty"))
        let opened = try #require(try StateStore<ServerState>.readExisting(directory:fixture.directory))
        #expect(opened.workspaceID == id)
        #expect(opened.app.settings.preference == state.app.settings.preference)
        #expect(opened.tokenOwners == state.tokenOwners)
        if kind == "data" {
            #expect(opened.app.projects.first?.id == project.id)
            #expect(opened.app.chats.first?.messages.first?.text == "Saved message")
            #expect(opened.context.notes[note.id]?.value == note.value)
            #expect(opened.components.settings[component]?["language"]?.text == "zh-Hans")
        }
        #expect(try workspace.identity(stopped:true,idle:true) == proof)
    }

    @Test func missingAndIncompatibleDatabasesStayUntouched() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let workspace = HostWorkspace(directory:fixture.directory)
        #expect(try workspace.residue() == "empty")
        #expect(throws:StorageError.self) { try workspace.identity(stopped:true) }
        var state = ServerState()
        state.schemaVersion = 999
        state.workspaceID = UUID()
        _ = try StateStore(directory:fixture.directory,defaultState:state)
        #expect(throws:(any Error).self) { try workspace.identity(stopped:true) }
        #expect(try workspace.residue() == "partial")
        #expect(fixture.exists("aides.sqlite3"))
        let absent = HostWorkspace(directory:fixture.directory.appending(path:"absent"))
        #expect(try absent.residue() == "missing")
        #expect(throws:StorageError.self) { try absent.identity(stopped:true) }
        #expect(!fixture.exists("absent"))
    }

    @Test func proofRequiresDatabaseAndDirectoryIdentity() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        var state = ServerState()
        state.workspaceID = UUID()
        let store = try StateStore(directory:fixture.directory,defaultState:state)
        let workspace = HostWorkspace(directory:fixture.directory)
        let initial = try workspace.identity(stopped:true)
        #expect(initial.id == state.workspaceID)
        try await store.update { $0.workspaceID = UUID() }
        #expect(throws:StorageError.self) { try workspace.erase(matching:initial.proof) }
        #expect(fixture.exists("aides.sqlite3"))
        try workspace.erase(matching:workspace.identity(stopped:true).proof)
        #expect(!fixture.exists("aides.sqlite3"))
    }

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
        state.workspaceID = UUID()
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

        let proof = try workspace.identity(stopped:true).proof
        try workspace.erase(matching:proof)
        #expect(throws:StorageError.self) { try workspace.erase(matching:proof) }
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
        #expect(throws: StorageError.self) { try workspace.erase(matching:"invalid") }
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
            root = URL(fileURLWithPath:"/private/tmp").appending(path:"aides-host-" + UUID().uuidString)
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
