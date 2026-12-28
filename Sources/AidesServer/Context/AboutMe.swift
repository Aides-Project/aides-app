import AidesCore
import Foundation
import Vapor

/// One workspace row. Its random generation proves presence during restore
/// without placing a short-value digest in the workspace snapshot.
struct WorkspaceDetails: Codable, Sendable {
    var generation = UUID()
    var settings: AboutMe

    static func checked(_ raw: String, field: AboutMeField) throws -> String {
        let invalid = Abort(.badRequest, reason: "Check this value before saving.")
        if field == .scheduleTimeZone {
            guard AboutMeField.validZone(raw) else { throw invalid }
            return raw
        }
        let value = raw.trimmingCharacters(in: .whitespaces)
        guard raw.utf8.count <= 320, (1...40).contains(value.count),
              !raw.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) ||
                CharacterSet.newlines.contains($0) || $0.properties.isDefaultIgnorableCodePoint }),
              value.contains(where: \.isLetter), CloudBoundary.classify(value) == .ordinary,
              ServerState.safeNote(value) else { throw invalid }
        return value
    }

    func validate(workspace: UUID?, expected: UUID?) throws {
        guard workspace == settings.workspace, generation == expected,
              settings.preferredName.revision > 0 || settings.scheduleTimeZone.revision > 0 else {
            throw StorageError("Mismatched workspace details.")
        }
        for field in AboutMeField.allCases {
            let item = settings[field]
            guard item.revision >= 0, item.revision < Int.max else { throw StorageError("Invalid details revision.") }
            if let value = item.value {
                guard item.revision > 0, (try? Self.checked(value, field: field)) == value else {
                    throw StorageError("Invalid workspace details.")
                }
            }
        }
    }
}

struct NameChoice: Sendable {
    let reference: PreferredNameUse
    let credential: String?
    let scope: ResolvedScope
    let model: TaskBasis.Model
    let expires: Date
    var acceptedTask: UUID?
}

extension ServerState {
    func aboutMe(workspace: UUID, device: UUID) throws -> AboutMe {
        try requirePairedDevice(device)
        guard workspace == workspaceID else { throw Abort(.conflict) }
        return context.details?.settings ?? AboutMe(workspace: workspace)
    }

    mutating func editAboutMe(_ edit: AboutMeEdit, device: UUID) throws {
        var settings = try aboutMe(workspace: edit.workspace, device: device)
        let previous = settings[edit.field]
        guard previous.revision == edit.revision, edit.revision < Int.max - 1 else {
            throw Abort(.conflict, reason: "Changed on another device. Review the current value.")
        }
        let value: String?
        switch edit.action {
        case .clear:
            guard previous.value != nil else { throw Abort(.conflict) }
            value = nil
        case .set(let raw): value = try WorkspaceDetails.checked(raw, field: edit.field)
        }
        settings[edit.field] = AboutMeValue(value, revision: previous.revision + 1)
        let record = WorkspaceDetails(settings: settings)
        context.details = record
        detailsGeneration = record.generation
        if edit.field == .preferredName { context.nameChoices.removeAll() }
        revise()
    }

    mutating func previewPreferredName(_ input: PreferredNameRequest, device: UUID) throws -> PreferredNamePreview {
        let field = try aboutMe(workspace: input.workspace, device: device).preferredName
        guard input.model.kind.supportsPreferredName, input.model.available(in: app),
              let model = app.models.first(where: { $0.id == input.model.modelID }) else { throw Abort(.forbidden) }
        let draft = input.draft
        let chat = app.chats.first { $0.id == draft.id } ??
            Chat(title: "", role: .task, projectID: draft.project, areaID: draft.area, id: draft.id)
        let scope = try resolve(chat)
        guard chat.archivedAt == nil, draft.project == chat.projectID,
              draft.area == chat.areaID || draft.area == scope.areaID else { throw Abort(.conflict) }
        guard let name = field.value else { return PreferredNamePreview(name: nil, use: nil) }
        let reference = PreferredNameUse(workspace: input.workspace, device: device, chat: chat.id,
                                         revision: field.revision, ticket: UUID())
        context.nameChoices = context.nameChoices.filter { $0.value.expires > .now }
        guard context.nameChoices.count < 512 else { throw Abort(.tooManyRequests) }
        context.nameChoices[reference.ticket] = NameChoice(reference: reference, credential: WorkspaceSession.current?.credential,
            scope: scope, model: .init(model), expires: Date().addingTimeInterval(900))
        return PreferredNamePreview(name: name, use: reference)
    }

    mutating func consumePreferredName(_ use: PreferredNameUse, device: UUID, chat: Chat, model: ModelProfile, task: UUID) throws {
        guard use.device == device, use.chat == chat.id, use.workspace == workspaceID,
              let choice = context.nameChoices[use.ticket], choice.reference == use, choice.acceptedTask == nil,
              choice.expires > .now, choice.credential == WorkspaceSession.current?.credential,
              choice.model == .init(model), choice.scope == (try resolve(chat)),
              context.details?.settings.preferredName.revision == use.revision,
              !runs.contains(where: { $0.chatID == chat.id && !$0.status.isTerminal })
        else { throw Abort(.conflict, reason: "Select your preferred name again. Your draft was kept.") }
        // Consumption is bound to this task. It is not an authorization for
        // another submission or for a fresh server process after restart.
        context.nameChoices[use.ticket]?.acceptedTask = task
    }
}

func registerAboutMeRoutes(_ api: RoutesBuilder, service: AidesService) {
    api.get("about-me", ":workspace") { request in
        let peer = try await service.authenticatedSession(request)
        guard request.parameters.get("workspace", as: UUID.self) == peer.workspace else { throw Abort(.conflict) }
        return try await json(service.store.snapshot().aboutMe(workspace: peer.workspace, device: peer.device))
    }
    api.get("about-me", ":workspace", "preferred-name") { request in
        let peer = try await service.authenticatedSession(request)
        guard request.parameters.get("workspace", as: UUID.self) == peer.workspace else { throw Abort(.conflict) }
        return try await json(service.store.snapshot().aboutMe(workspace: peer.workspace, device: peer.device).preferredName)
    }
    api.get("about-me", ":workspace", "schedule-zone") { request in
        let peer = try await service.authenticatedSession(request)
        guard request.parameters.get("workspace", as: UUID.self) == peer.workspace else { throw Abort(.conflict) }
        return try await json(service.store.snapshot().aboutMe(workspace: peer.workspace, device: peer.device).scheduleTimeZone)
    }
    api.post("about-me", "edit") { request in
        let device = try await service.authenticatedDevice(request)
        let edit = try decode(AboutMeEdit.self, request)
        return try await json(service.store.update { state in
            try state.editAboutMe(edit, device: device)
            return try state.aboutMe(workspace: edit.workspace, device: device)[edit.field]
        })
    }
    api.post("about-me", "preferred-name") { request in
        let device = try await service.authenticatedDevice(request)
        let preview = try decode(PreferredNameRequest.self, request)
        return try await json(service.store.update { state in try state.previewPreferredName(preview, device: device) })
    }
}
