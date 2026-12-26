import AidesCore
import Foundation
import Testing
import Vapor
@testable import AidesServer

struct ArtifactAccessTests {
    /// Synthetic workspace and two distinct, real pairing credentials. Exercise
    /// the registered Vapor responder including capability negotiation and 401s.
    @Test func artifactRouteRequiresLivePairingScopeAndPurpose() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let service = f.service
        let author = try await service.pair(code: service.host.createInvite(), name: "Author")
        let viewer = try await service.pair(code: service.host.createInvite(), name: "Viewer")
        let workspace = try #require(await service.store.snapshot().workspaceID)
        let bytes = Data("sample".utf8)
        let message = UUID()
        let prepared = try ArtifactFiles(directory: service.host.directory)
            .prepare(data: bytes, format: .text, workspaceID: workspace, chatID: f.chat.id,
                     messageID: message, areaID: f.chat.areaID, projectID: f.chat.projectID, source: .generated)
        let ref = prepared.record.ref
        let reply = Message("summary", role: .assistant, id: message, presentation: .init(blocks: [
            .init(id: "file", kind: "file", fallback: "file", artifact: ref)
        ]))
        let other = Area(name: "Other", icon: .book, sortOrder: 1)
        try await service.store.update { state in
            state.app.areas.append(other)
            state.app.chats[0].messages.append(reply)
            try prepared.insert(into: &state.artifacts)
            state.revise()
        }
        let app = try await Application.make(.testing)
        do {
            configureRoutes(app, service: service)
            func access(_ purpose: ArtifactPurpose = .display, area: UUID? = nil,
                        revision: Int = 1, host: UUID? = nil, owner: UUID? = nil) -> ArtifactAccess {
                .init(workspaceID: host ?? workspace, areaID: area ?? f.chat.areaID, chatID: f.chat.id,
                      messageID: owner ?? message, reference: .init(id: ref.id, revision: revision), purpose: purpose)
            }
            func post(_ body: ArtifactAccess, _ token: String, negotiated: Bool = true,
                      extra: String = "") async throws -> Response {
                var headers = HTTPHeaders()
                headers.bearerAuthorization = .init(token: token)
                if negotiated {
                    headers.add(name: ChatPresentationProtocol.header, value: ChatPresentationProtocol.version)
                }
                let encoded = try JSONEncoder().encode(body)
                let wire = Data(("{"+extra).utf8) + encoded.dropFirst()
                let request = Request(application: app, method: .POST, url: "/api/v1/chat/artifacts",
                                      headers: headers, collectedBody: ByteBuffer(bytes: wire),
                                      on: app.eventLoopGroup.next())
                return try await app.responder.current.respond(to: request).get()
            }
            #expect(try await post(access(), Host.token()).status == .unauthorized)
            #expect(try await post(access(), author.token, negotiated: false).status == .forbidden)
            for extra in [#""purpose":"export","#, #""path":"outside","#, #""deviceID":"unverified","#] {
                #expect(try await post(access(), author.token, extra: extra).status == .badRequest)
            }
            for attempt in [access(area: other.id), access(revision: 2), access(host: UUID()),
                            access(owner: UUID()), access(.edit)] {
                #expect(try await post(attempt, viewer.token).status == .notFound)
            }
            #expect(try await post(access(.run), viewer.token).status == .forbidden)
            #expect(try await post(access(.model), viewer.token).status == .forbidden)
            let response = try await post(access(), viewer.token)
            #expect(response.status == .ok)
            #expect(response.headers.first(name: .cacheControl) == "no-store")
            let header = try #require(response.headers.first(name: ArtifactDescriptor.header))
            let metadata = try #require(Data(base64Encoded: header))
            let descriptor = try JSONDecoder().decode(ArtifactDescriptor.self, from: metadata)
            #expect(descriptor.verified(try #require(response.body.data), for: access())?.data == bytes)
            #expect(!String(decoding: metadata, as: UTF8.self).contains(prepared.record.blobID.uuidString))
            _ = try await service.revoke(viewer.deviceID, deviceID: author.deviceID)
            #expect(try await post(access(.export), viewer.token).status == .unauthorized)
            #expect(try await post(access(.saveAs), author.token).status == .ok)
            try await service.store.update { state in
                state.app.chats[0].archivedAt = .now
                state.revise()
            }
            #expect(try await post(access(), author.token).status == .ok)
            try await service.store.update { state in
                state.app.chats[0].messages.removeAll()
                state.revise()
            }
            #expect(await service.store.snapshot().artifacts.isEmpty)
            #expect(try await post(access(), author.token).status == .notFound)
        } catch {
            try? await app.asyncShutdown()
            throw error
        }
        try await app.asyncShutdown()
    }

    @Test func artifactReferencesDoNotGrantSourceAccessOrExtendExpiry() throws {
        var state = ServerState()
        let workspace = UUID()
        state.workspaceID = workspace
        let device = PairedDevice(name: "Viewer")
        state.app.devices = [device]
        var chat = Chat(title: "Test", role: .task)
        let ref = ArtifactRef(id: UUID(), revision: 1)
        let message = Message("summary", role: .assistant, presentation: .init(blocks: [
            .init(id: "item", kind: "file", fallback: "result", artifact: ref)
        ]))
        chat.messages = [message]
        state.app.chats = [chat]
        let id = UUID()
        func record(_ source: ArtifactSource, expires: Date? = nil) -> ArtifactRecord {
            .init(blobID: id, ref: ref, workspaceID: workspace, chatID: chat.id, messageID: message.id,
                  areaID: nil, projectID: nil, format: .text, byteCount: 4, sha256: ArtifactFormat.digest(Data("text".utf8)),
                  createdAt: .now, source: source, expiresAt: expires)
        }
        func visible(_ viewer: UUID) -> Bool {
            state.canDisplayArtifact(ref, chatID: chat.id, messageID: message.id, deviceID: viewer)
        }
        state.artifacts[id] = record(.generated)
        #expect(visible(device.id))
        #expect(!visible(UUID()))
        for source: ArtifactSource in [.component(installationID: UUID(), bindingID: UUID(), operationID: UUID()),
                                       .document(documentID: UUID(), version: 1), .operation(UUID())] {
            state.artifacts[id] = record(source)
            #expect(!visible(device.id))
        }
        let binding = UUID()
        let restricted = ArtifactSource.component(installationID: UUID(), bindingID: binding, operationID: UUID())
        let limit = Int(Date.now.timeIntervalSince1970) + 300
        state.components.settings[binding] = .object(["expires": .int(limit)])
        #expect(state.artifactDeadline(record(restricted, expires: .distantFuture)) ==
                Date(timeIntervalSince1970: Double(limit)))
        #expect(state.artifactDeadline(record(restricted, expires: .distantPast)) == .distantPast)
        #expect(state.artifactDeadline(record(.generated)) == nil)
        state.artifacts[id] = record(.generated, expires: .distantPast)
        #expect(!visible(device.id))
        state.pruneUnownedArtifacts()
        #expect(state.artifacts.isEmpty)
    }
}

extension ArtifactAccessTests {
    @Test func artifactMonitorCollectsRemovedOwnershipWithoutDeletingAnIndependentCopy() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let service = f.service
        let workspace = try #require(await service.store.snapshot().workspaceID)
        let files = ArtifactFiles(directory: service.host.directory)
        let data = Data("same bytes".utf8)
        let localCopy = f.root.appending(path: "user.txt")
        try data.write(to: localCopy)
        func publish() async throws -> ArtifactRecord {
            let id = UUID()
            let object = try files.prepare(data: data, format: .text, workspaceID: workspace, chatID: f.chat.id,
                                           messageID: id, areaID: f.chat.areaID, projectID: f.project.id, source: .generated)
            let reply = Message("file", role: .assistant, id: id, presentation: .init(blocks: [
                .init(id: "file", kind: "file", fallback: "file", artifact: object.record.ref)
            ]))
            try await service.store.update { state in
                state.app.chats[0].messages.append(reply)
                try object.insert(into: &state.artifacts)
                state.revise()
            }
            return object.record
        }
        let first = try await publish()
        let second = try await publish()
        let monitor = Task { await service.monitorArtifactRemovals() }
        defer { monitor.cancel() }
        try await service.store.update { state in
            state.app.chats[0].messages.removeAll { $0.id == first.messageID }
            state.revise()
        }
        let file = service.host.directory.appending(path: ArtifactFiles.folderName)
            .appending(path: workspace.uuidString).appending(path: first.blobID.uuidString + ".blob")
        for _ in 0..<100 {
            if !FileManager.default.fileExists(atPath: file.path) { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(throws: ArtifactFileError.unavailable) { try files.read(first) }
        #expect(try files.read(second) == data)
        #expect(try Data(contentsOf: localCopy) == data)
        monitor.cancel()
        await monitor.value
    }
}
