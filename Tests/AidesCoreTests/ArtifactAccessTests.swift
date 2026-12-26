import AidesCore
import Foundation
import Testing

@Test func artifactResponseIsBoundToRequestAndValidatedBeforeUse() throws {
    let data = Data("data".utf8)
    let workspace = UUID(), area = UUID(), chat = UUID(), message = UUID(), id = UUID()
    func access(_ purpose: ArtifactPurpose = .display, revision: Int = 1) -> ArtifactAccess {
        .init(workspaceID: workspace, areaID: area, chatID: chat, messageID: message,
              reference: .init(id: id, revision: revision), purpose: purpose)
    }
    func descriptor(_ format: ArtifactFormat = .text, expiry: Date? = nil,
                    purpose: ArtifactPurpose = .display) -> ArtifactDescriptor {
        .init(access: access(purpose), format: format, byteCount: data.count,
              sha256: ArtifactFormat.digest(data), expiresAt: expiry)
    }
    let bytes = try JSONEncoder().encode(descriptor())
    let response = try JSONDecoder().decode(ArtifactDescriptor.self, from: bytes)
    #expect(response.verified(data, for: access())?.data == data)
    #expect(response.verified(data, for: access(.export)) == nil)
    #expect(response.verified(data, for: access(revision: 2)) == nil)
    #expect(response.verified(data.dropLast(), for: access()) == nil)
    #expect(response.verified(Data("DATA".utf8), for: access()) == nil)
    #expect(descriptor(.png).verified(data, for: access()) == nil)
    #expect(descriptor(expiry: .distantPast).verified(data, for: access()) == nil)
    #expect(!response.matches(access(), length: -1))
    for purpose: ArtifactPurpose in [.run, .model] {
        #expect(descriptor(purpose: purpose).verified(data, for: access(purpose)) == nil)
    }
}

@Test func artifactOwnerMustStillBeVisibleInTheSameAreaAndMessage() throws {
    let area = Area(name: "A", icon: .folder, sortOrder: 1)
    let project = Project(name: "P", areaID: area.id)
    var app = AppState()
    app.areas = [area]
    app.projects = [project]
    let ref = ArtifactRef(id: UUID(), revision: 2)
    let message = Message("result", role: .assistant, presentation: .init(blocks: [
        .init(id: "file", kind: "file", fallback: "result", artifact: ref)
    ]))
    var chat = Chat(title: "chat", role: .project, projectID: project.id)
    chat.messages = [message]
    app.chats = [chat]
    let access = ArtifactAccess(workspaceID: UUID(), areaID: area.id, chatID: chat.id,
                                messageID: message.id, reference: ref, purpose: .display)
    #expect(access.owningMessage(in: app) == message)
    app.chats[0].areaID = UUID()
    #expect(access.owningMessage(in: app) == nil)
    app.chats[0].areaID = area.id
    app.chats[0].messages[0] = message.displaying("private", until: .distantFuture)
    #expect(access.owningMessage(in: app) == nil)
    app.chats[0].messages[0] = message
    app.projects.removeAll()
    #expect(access.owningMessage(in: app) == nil)
}
