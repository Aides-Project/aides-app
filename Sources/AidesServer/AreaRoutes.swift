import Vapor
import AidesCore

func registerAreaRoutes(_ api: RoutesBuilder, service: AidesService) {
    api.post("areas") { request in
        let device = try await service.authenticatedDevice(request)
        return try await json(service.createArea(decode(AreaDetails.self, request), deviceID: device))
    }
    api.post("areas", "order", "move") { request in
        let device = try await service.authenticatedDevice(request)
        return try await json(service.moveArea(decode(AreaMove.self, request), deviceID: device))
    }
    api.post("areas", ":id") { request in
        let device = try await service.authenticatedDevice(request)
        return try await json(service.editArea(id(request), input: decode(AreaDetails.self, request), deviceID: device))
    }
    api.post("projects") { request in
        let device = try await service.authenticatedDevice(request)
        return try await json(service.createProject(decode(NewProject.self, request), deviceID: device))
    }
    api.post("projects", ":id", "area") { request in
        let device = try await service.authenticatedDevice(request)
        let input = try decode(ProjectAreaChange.self, request)
        return try await json(service.adoptProject(id(request), into: input.areaID, deviceID: device))
    }
}
