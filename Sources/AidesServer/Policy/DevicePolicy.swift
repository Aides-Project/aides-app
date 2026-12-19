import AidesCore
import Foundation
import Vapor

extension DeviceBoard {
    mutating func revoke(_ id: UUID) {
        if host == id { host = nil }
        profiles.removeAll { $0.id == id }
        invalidate(id)
    }

    mutating func invalidate(_ id: UUID, targetOnly: Bool = false) {
        for i in tickets.indices {
            let t = tickets[i]
            guard !targetOnly || t.basis.target == id,
                  [t.basis.origin,t.basis.target,t.basis.caller,t.approver].contains(id),
                  [.pending,.approved,.dispatched].contains(t.status) else { continue }
            tickets[i].stop()
        }
    }
}

extension FileTicket {
    mutating func stop() {
        let live = status == .dispatched
        status = live ? .unknown : .denied
        sequence += 1
        var uncertain = live
        for i in outcomes.indices where outcomes[i] == .ready {
            outcomes[i] = uncertain ? .unknown : .unattempted
            uncertain = false
        }
    }
}

extension Policy {
    func resolveTurn(_ request:ContextRequest,text:String,selected:UUID?,cloud:Bool,in state:ServerState) throws -> DeviceTurn {
        let board = state.devices ?? DeviceBoard()
        let action = FileAction.intent(text)
        if let selected { try state.requirePairedDevice(selected) }
        var matches = Set<UUID>()
        if let selected { matches.insert(selected) }
        let q = text.lowercased()
        let here = ["这台电脑","我现在的电脑","本机","这台 mac","this mac","this computer","my current computer"].contains(where:q.contains)
        let host = ["主机","workspace host","the host"].contains(where:q.contains) || request.projectWork != nil && action != .save
        if here { matches.insert(request.deviceID) }
        if host, let id = board.host { matches.insert(id) }
        if action != nil {
            for profile in board.profiles where !profile.alias.isEmpty && q.contains(profile.alias.lowercased()) {
                matches.insert(profile.id)
            }
        }
        let clarify = matches.count > 1 || host && board.host == nil || action != nil && matches.isEmpty
        return DeviceTurn(id:request.taskID,chat:request.scope.chatID,origin:request.deviceID,host:board.host,
                          target:clarify ? nil : matches.first,action:action,clarify:clarify,cloud:cloud)
    }

    func validated(_ basis:FileBasis, in state:ServerState, board:DeviceBoard) throws -> FolderGrant {
        try state.requirePairedDevice(basis.origin)
        try state.requirePairedDevice(basis.caller)
        try state.requirePairedDevice(basis.target)
        guard basis.workspace == state.workspaceID, basis.expires > .now,
              let run = state.runs.first(where:{ $0.id == basis.run }), run.status != .cancelled, run.status != .failed,
              let chat = state.app.chats.first(where:{ $0.id == run.chatID && $0.archivedAt == nil }),
              chat.approval?.version == basis.policy,
              let pin = state.context.requests[basis.run], pin.deviceID == basis.origin,
              pin.scope.areaID == chat.areaID, pin.scope.projectID == chat.projectID,
              let profile = board.profiles.first(where: { $0.id == basis.target && $0.enabled && $0.version == 1 }),
              let grant = profile.grant, grant.matches(chat), grant.workspace == basis.workspace,
              grant.id == basis.resource, grant.device == basis.target, grant.version == basis.generation
        else { throw Abort(.conflict,reason:"Review file access and the target again.") }
        return grant
    }

    func steps(_ call:DeviceCall, action:FileAction, grant:FolderGrant) throws -> [FileStep] {
        let entries = grant.listing
        let source = entries.first { !$0.directory && $0.name == call.source }
        let name = call.name ?? ""
        let exists = entries.contains { $0.name.caseInsensitiveCompare(name) == .orderedSame }
        if [.save,.folder,.rename,.organize].contains(action), !FileAction.leaf(name) { throw Abort(.badRequest) }
        switch action {
        case .list: return [.init(name:grant.label)]
        case .save:
            guard name.lowercased().hasSuffix(".md") else { throw Abort(.badRequest) }
            return [.init(name:name,conflict:exists)]
        case .folder: return [.init(name:name,conflict:exists)]
        case .rename, .read:
            guard let source else { throw Abort(.badRequest) }
            return [.init(source:source,name:action == .read ? source.name : name,conflict:action == .rename && exists)]
        case .organize:
            let parent = entries.first { $0.name == name }
            guard parent?.directory != false else { throw Abort(.conflict) }
            let suffix = call.source?.lowercased() ?? "pdf"
            let selected = entries.filter { !$0.directory && $0.name.lowercased().hasSuffix("." + suffix) }
            guard !selected.isEmpty, selected.count <= 64 else { throw Abort(.badRequest) }
            return selected.map { .init(source:$0,name:$0.name,folder:name,parent:parent,
                                        conflict:parent?.conflicts?.contains($0.name) == true) }
        }
    }
}
