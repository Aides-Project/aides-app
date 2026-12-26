import AidesCore
import Foundation
import Vapor

extension AidesService {
    func createArea(_ input: AreaDetails, deviceID: UUID) async throws -> AppState {
        let name = try Self.required(input.name, max: 80)
        return try await change(deviceID: deviceID) { state in
            try state.requirePairedDevice(deviceID)
            let id = input.id ?? UUID()
            guard !state.app.areas.contains(where: { $0.id == id }) else {
                throw Abort(.conflict, reason: "This Area already exists.")
            }
            // Areas are appended only, so the saved count determines the next position.
            state.app.areas.append(Area(id: id, name: name, icon: input.selectedIcon,
                                        sortOrder: state.app.areas.count, tint: input.selectedTint))
        }
    }

    func editArea(_ id: UUID, input: AreaDetails, deviceID: UUID) async throws -> AppState {
        let name = try Self.required(input.name, max: 80)
        return try await change(deviceID: deviceID) { state in
            try state.requirePairedDevice(deviceID)
            guard let index = state.app.areas.firstIndex(where: { $0.id == id }) else {
                throw Abort(.notFound, reason: "This Area no longer exists.")
            }
            guard let base = input.expected else {
                state.app.areas[index].name = name
                input.applyAppearance(to: &state.app.areas[index])
                return
            }
            let current = state.app.areas[index]
            // Merge disjoint edits on the host even if the subscription has not
            // delivered a peer's change yet. Never overwrite a divergent value.
            func merge<T: Equatable>(_ original: T, _ latest: T, _ edit: T) throws -> T {
                if edit == original { return latest }
                guard latest == original || latest == edit else {
                    throw Abort(.conflict, reason: "These settings changed. Refresh before saving.")
                }
                return edit
            }
            guard base.id == id else { throw Abort(.conflict) }
            var updated = current
            updated.name = try merge(base.name, current.name, name)
            updated.icon = try merge(base.icon, current.icon, input.selectedIcon)
            updated.tint = try merge(base.tint, current.tint, input.selectedTint)
            state.app.areas[index] = updated
        }
    }

    func moveArea(_ move: AreaMove, deviceID: UUID) async throws -> AppState {
        try await change(deviceID: deviceID) { state in
            try state.requirePairedDevice(deviceID)
            guard let areas = move.applying(to: state.app.areas) else {
                throw Abort(.conflict, reason: "Area order changed. Try again.")
            }
            state.app.areas = areas
        }
    }

    func createProject(_ input: NewProject, deviceID: UUID) async throws -> AppState {
        let name = try Self.required(input.name, max: 120)
        return try await change(deviceID: deviceID) { state in
            try state.requirePairedDevice(deviceID)
            try state.requireArea(input.areaID)
            let id = input.id ?? UUID()
            guard !state.app.projects.contains(where: { $0.id == id }) else {
                throw Abort(.conflict, reason: "This project already exists.")
            }
            state.app.projects.append(Project(name: name, areaID: input.areaID, id: id))
        }
    }

    func adoptProject(_ id: UUID, into areaID: UUID, deviceID: UUID) async throws -> AppState {
        try await change(deviceID: deviceID) { state in
            try state.requirePairedDevice(deviceID)
            try state.requireArea(areaID)
            guard let project = state.app.projects.firstIndex(where: { $0.id == id }) else {
                throw Abort(.notFound, reason: "This project no longer exists.")
            }
            if let currentArea = state.app.projects[project].areaID, currentArea != areaID {
                throw Abort(.conflict, reason: "This project already belongs to another Area.")
            }
            if state.app.projects[project].areaID == nil {
                state.contextRevision = (state.contextRevision ?? 0) + 1
            }
            state.app.projects[project].areaID = areaID
            for index in state.app.chats.indices where state.app.chats[index].projectID == id {
                state.app.chats[index].areaID = areaID
            }
        }
    }
}

extension ServerState {
    func requirePairedDevice(_ deviceID: UUID) throws {
        // Check an incoming caller's original credential at the existing
        // transaction boundary. Other participants keep their own identity.
        if let caller = WorkspaceSession.current, caller.device == deviceID {
            return try caller.validate(in: self)
        }
        guard app.devices.contains(where: { $0.id == deviceID }) else { throw Abort(.unauthorized) }
    }

    func requireArea(_ areaID: UUID) throws {
        guard app.areas.contains(where: { $0.id == areaID }) else {
            throw Abort(.notFound, reason: "This Area no longer exists.")
        }
    }

    func chatArea(_ areaID: UUID?, projectID: UUID?) throws -> UUID? {
        if let projectID {
            guard let project = app.projects.first(where: { $0.id == projectID }) else {
                throw Abort(.notFound, reason: "This project no longer exists.")
            }
            guard areaID == nil || areaID == project.areaID else {
                throw Abort(.badRequest, reason: "A project chat must use its project's Area.")
            }
            return project.areaID
        }
        if let areaID { try requireArea(areaID) }
        return areaID
    }
}
