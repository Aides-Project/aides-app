import AidesCore
import Foundation
import Vapor

func registerFileLocationRoutes(_ api: RoutesBuilder, service: AidesService) {
    api.on(.POST, "file-locations", body:.collect(maxSize:"8kb")) { request in
        let device = try await service.authenticatedDevice(request)
        let call = try decode(FileLocationRequest.self, request)
        let reply: FileLocationReply
        do {
            reply = try await service.fileLocation(call,device:device)
        } catch let error as ComponentAdapterError {
            let status: FileLocationStatus = switch error {
            case .conflict: .conflict
            case .denied: .denied
            case .unknown: .unknown
            case .unavailable, .limit: .unavailable
            default: .failed
            }
            reply = .init(status:status)
        }
        guard try await service.authenticatedDevice(request) == device else { throw Abort(.unauthorized) }
        return try json(reply)
    }
}

extension FileLocationServing {
    func fileLocation(_ call: FileLocationRequest, device: UUID,
                      delivery: ComponentDelivery = .init()) async throws -> FileLocationReply {
        guard call.query.utf8.count <= 256, call.query.rangeOfCharacter(from:.controlCharacters) == nil,
              (0...10_000).contains(call.offset), call.name == nil || [.mkdir,.rename].contains(call.action),
              call.destination == nil || [.move,.select].contains(call.action),
              call.query.isEmpty || call.action == .browse, call.offset == 0 || [.browse,.preview].contains(call.action)
        else { throw ComponentAdapterError.invalid }
        if call.reference == nil, call.action == nil, call.item == nil {
            let desktops = await AppleBroker.shared.devices(in:store)
            let state = await store.snapshot()
            let locations = try state.fileLocations(workspace:call.workspace,area:call.area,project:call.project,
                                                    device:device,desktops:desktops)
                .filter { call.supports($0.provider) }
            return .init(status:locations.isEmpty ? .empty : .available,locations:locations.map(\.location))
        }
        guard let reference = call.reference, let action = call.action, reference.workspace == call.workspace,
              reference.area == call.area, reference.project == call.project, action != .read, action != .create
        else { throw ComponentAdapterError.denied }
        let scope = try await resolveFileLocation(reference,item:call.item,device:device)
        guard call.supports(scope.provider), scope.location.actions.contains(action) else { throw ComponentAdapterError.denied }
        let reply: FileLocationReply
        if action == .select {
            guard call.destination == reference.page.uuidString else { throw ComponentAdapterError.denied }
            reply = .init(status:.available,selection:try await scope.selection(for:device,page:call.destination))
        } else {
            let input: CJ
            let target: ResolvedLocationItem?
            if action == .browse {
                target = nil
                input = try scope.browseInput(call)
            } else {
                target = try await store.snapshot().context.fileLocationTickets.item(call.destination,reference:reference,device:device)
                var version: String?
                if action == .mkdir && scope.item == nil && [.onedrive,.googledrive,.dropbox].contains(scope.provider) {
                    let root = try await invokeLocation(scope,action:.browse,input:scope.browseInput(call),id:UUID(),device:device,delivery:delivery)
                    guard root["status"] == .string("ok"), root["data"]?["resource"] == .string(scope.resource),
                          root["data"]?["folder"] == .string("") else { throw ComponentAdapterError.conflict }
                    version = root["data"]?["version"]?.stringValue
                }
                input = try scope.itemInput(call,action:action,target:target,rootVersion:version)
            }
            let result = try await invokeLocation(scope,action:action,input:input,id:call.requestID,device:device,delivery:delivery)
            if result["status"] == .string("waiting"), let approval = result["approval"]?.uuid {
                let key: FileLocationAction = scope.provider == .webdav && action == .rename ? .move : action
                let summary = [scope.location.name, scope.location.root, scope.location.account, scope.item?.name,
                               target?.name, call.name].compactMap { $0 }.joined(separator:" · ")
                reply = .init(status:.waiting,approval:approval,approvalPage:scope.operations[key]?.page.id,summary:summary)
            } else if result["status"] == .string("ok"), let output = result["data"] {
                if action == .browse {
                    reply = try await FileLocationProjection.page(output,resolved:scope,request:call,device:device,store:store)
                } else {
                    reply = try FileLocationProjection.detail(output,provider:scope.provider,item:scope.item,action:action,ticket:call.item)
                }
            } else {
                reply = .init(status:FileLocationProjection.status(result))
            }
        }
        // Never deliver late results after revocation, disconnection or a
        // same-ID replacement. A subsequent retry must start at the picker.
        _ = try await resolveFileLocation(reference,item:call.item,device:device)
        return reply
    }
}
