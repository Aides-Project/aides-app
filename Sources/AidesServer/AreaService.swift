import AidesCore
import Foundation
import Vapor

extension AidesService {
    func createArea(_ input: AreaDetails, deviceID: UUID) async throws -> AppState {
        let name = try Self.required(input.name, max: 80)
        return try await change { state in
            try state.requirePairedDevice(deviceID)
            let id = input.id ?? UUID()
            guard !state.app.areas.contains(where: { $0.id == id }) else {
                throw Abort(.conflict, reason: "This Area already exists.")
            }
            // Areas are appended only, so the saved count determines the next position.
            state.app.areas.append(Area(id: id, name: name, icon: input.symbol ?? input.icon,
                                        sortOrder: state.app.areas.count, tint: input.color ?? .monochrome))
        }
    }

    func editArea(_ id: UUID, input: AreaDetails, deviceID: UUID) async throws -> AppState {
        let name = try Self.required(input.name, max: 80)
        return try await change { state in
            try state.requirePairedDevice(deviceID)
            guard let index = state.app.areas.firstIndex(where: { $0.id == id }) else {
                throw Abort(.notFound, reason: "This Area no longer exists.")
            }
            state.app.areas[index].name = name
            // A legacy rename echoes the fallback symbol and has no color field.
            if let symbol = input.symbol { state.app.areas[index].icon = symbol }
            else if input.icon != state.app.areas[index].icon.fallback { state.app.areas[index].icon = input.icon }
            if let color = input.color { state.app.areas[index].tint = color }
        }
    }

    func moveArea(_ move: AreaMove, deviceID: UUID) async throws -> AppState {
        try await change { state in
            try state.requirePairedDevice(deviceID)
            guard let areas = move.applying(to: state.app.areas) else {
                throw Abort(.conflict, reason: "Area order changed. Try again.")
            }
            state.app.areas = areas
        }
    }

    func createProject(_ input: NewProject, deviceID: UUID) async throws -> AppState {
        let name = try Self.required(input.name, max: 120)
        return try await change { state in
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
        try await change { state in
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
