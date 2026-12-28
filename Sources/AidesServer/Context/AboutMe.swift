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
        case .set(let raw):
            // Continue to decode, validate and clear existing records. Even
            // older paired clients cannot create or replace a name.
            guard edit.field == .scheduleTimeZone else {
                throw Abort(.gone, reason: "Saved preferred names can only be cleared.")
            }
            value = try WorkspaceDetails.checked(raw, field: edit.field)
        }
        settings[edit.field] = AboutMeValue(value, revision: previous.revision + 1)
        let record = WorkspaceDetails(settings: settings)
        context.details = record
        detailsGeneration = record.generation
        if edit.field == .preferredName { context.nameChoices.removeAll() }
        revise()
    }
}

func registerAboutMeRoutes(_ api: RoutesBuilder, service: AidesService) {
    api.get("about-me", ":workspace") { request in
        let peer = try await service.authenticatedSession(request)
        guard request.parameters.get("workspace", as: UUID.self) == peer.workspace else { throw Abort(.conflict) }
        return try await json(service.store.snapshot().aboutMe(workspace: peer.workspace, device: peer.device))
    }
    api.get("about-me", ":workspace", "preferences") { request in
        let peer = try await service.authenticatedSession(request)
        guard request.parameters.get("workspace", as: UUID.self) == peer.workspace else { throw Abort(.conflict) }
        let settings = try await service.store.snapshot().aboutMe(workspace: peer.workspace, device: peer.device)
        return try json(WorkspacePreferences(settings))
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
    api.post("about-me", "preferred-name") { request async throws -> Response in
        _ = try await service.authenticatedDevice(request)
        throw Abort(.gone, reason: "Preferred names are no longer available for new replies.")
    }
}
