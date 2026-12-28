import AidesCore
import Foundation
import Testing
@testable import AidesServer

// Synthetic snapshots of an older host. Keep these constructors out of the
// product, including debug builds. Public routes always enforce retirement.
extension ServerState {
    mutating func seedLegacyDetail(_ edit: AboutMeEdit, device: UUID) throws {
        guard edit.field == .preferredName, case .set(let raw) = edit.action else {
            return try editAboutMe(edit, device: device)
        }
        var settings = try aboutMe(workspace: edit.workspace, device: device)
        guard settings.preferredName.revision == edit.revision else { throw StorageError("Stale test record") }
        let value = try WorkspaceDetails.checked(raw, field: .preferredName)
        settings.preferredName = AboutMeValue(value, revision: edit.revision + 1)
        let record = WorkspaceDetails(settings: settings)
        context.details = record
        detailsGeneration = record.generation
        context.nameChoices.removeAll()
        revise()
    }

    mutating func seedLegacyChoice(_ input: PreferredNameRequest, device: UUID) throws -> PreferredNamePreview {
        let field = try aboutMe(workspace: input.workspace, device: device).preferredName
        guard let name = field.value else { return PreferredNamePreview(name: nil, use: nil) }
        let draft = input.draft
        let chat = app.chats.first { $0.id == draft.id } ??
            Chat(title: "", role: .task, projectID: draft.project, areaID: draft.area, id: draft.id)
        let model = try #require(app.models.first { $0.id == input.model.modelID })
        let reference = PreferredNameUse(workspace: input.workspace, device: device, chat: chat.id,
                                         revision: field.revision, ticket: UUID())
        context.nameChoices[reference.ticket] = NameChoice(reference: reference, credential: WorkspaceSession.current?.credential,
            scope: try resolve(chat), model: .init(model), expires: Date().addingTimeInterval(900))
        return PreferredNamePreview(name: name, use: reference)
    }
}

extension AidesService {
    /// Start downstream privacy and interruption tests with an already accepted
    /// task. No model or HTTP request is made during fixture construction.
    func seedAcceptedName(in id: UUID, input: NewMessage, deviceID: UUID) async throws {
        let hostInfo = host.deviceDescription
        try await store.update { state in
            let use = try #require(input.selection?.preferredName)
            let index = try #require(state.app.chats.firstIndex { $0.id == id })
            let model = try #require(state.app.models.first { $0.id == input.modelID })
            let scope = try state.resolve(state.app.chats[index])
            let choice = try #require(state.context.nameChoices[use.ticket])
            let request = try #require(input.requestID)
            try #require(use.device == deviceID && use.chat == id && choice.reference == use && choice.acceptedTask == nil)
            try #require(choice.scope == scope && choice.model == TaskBasis.Model(model) && model.kind.supportsPreferredName)
            try #require(choice.credential == WorkspaceSession.current?.credential && input.approveCloud == false)
            let replyID = UUID()
            state.context.nameChoices[use.ticket]?.acceptedTask = replyID
            let message = Message(input.text, role: .user, id: ChatSubmission.messageID(device: deviceID, chat: id, request: request))
            if state.app.chats[index].messages.isEmpty { state.app.chats[index].disableAutomaticTitle() }
            state.app.chats[index].modelID = model.id
            state.app.chats[index].messages.append(message)
            try state.enqueueMessage(message, input: input, replyID: replyID, deviceID: deviceID,
                scope: scope, model: model, hostInfo: hostInfo, submissionDigest: TaskBasis.fingerprint(input))
            state.revise()
        }
    }
}
