import AidesCore
import Foundation
import Vapor

extension ServerState {
    /// A stale participant invalidates the operation, not the authenticated session.
    func requireDeviceParticipant(_ id: UUID) throws {
        guard app.devices.contains(where: { $0.id == id }) else { throw Abort(.conflict) }
    }
}

extension DeviceBoard {
    mutating func revoke(_ id: UUID) {
        if host == id {
            host = profiles.first { $0.id != id && $0.verifiedHost == true && uniqueProfileIndex($0.id) != nil }?.id
        }
        profiles.removeAll { $0.id == id }
        aliases?.removeAll { $0.id == id }
        for i in profiles.indices where profiles[i].folderRequest?.requester == id {
            cancelFolder(at: i)
        }
        advanceAccess()
        invalidate(id)
    }

    mutating func storeAlias(_ alias: DeviceAlias) {
        aliases?.removeAll { $0.id == alias.id }
        aliases?.append(alias)
        if let i = uniqueProfileIndex(alias.id) {
            profiles[i].alias = alias.value
        }
        advanceAccess()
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
    func editAlias(_ input: DeviceCall, device: UUID, board: inout DeviceBoard, state: ServerState) throws {
        guard let target = input.target, let revision = input.aliasRevision, let value = input.name,
              DeviceAlias.valid(value), input.profile == nil, input.edit == nil, input.localProof == nil,
              input.conditionalHostProof == nil, input.systemDelivery == nil, input.decision == nil,
              input.pageQuery == nil, input.grant == nil, input.data == nil
        else { throw Abort(.badRequest) }
        try state.requireDeviceParticipant(target)
        guard let current = board.aliases?.first(where: { $0.id == target }),
              current.revision == revision, value != current.value else { throw Abort(.conflict) }
        board.storeAlias(DeviceAlias(target, value: value, editor: device))
    }

    /// A device reference describes the selected participant. Only an
    /// independently validated DeviceCall can plan a file operation. Do not
    /// resolve aliases, infer a command, or override the picker from chat.
    func resolveTurn(_ request: ContextRequest, text _: String, selected: UUID?, cloud: Bool,
                     sender: DeviceDescription? = nil, hostInfo: DeviceDescription = .current,
                     in state: ServerState) throws -> DeviceTurn {
        let board = state.devices ?? DeviceBoard()
        if let selected { try state.requireDeviceParticipant(selected) }
        let initiator = board.uniqueProfile(request.deviceID)
        let hostID = board.host
        let local = hostID == request.deviceID
        // A bound project check always runs on its authorized host. A
        // headless host need not have a registered desktop participant.
        let bound = request.projectWork != nil
        let conflict = bound && selected != nil && selected != hostID
        let target = bound ? hostID : selected
        var turn = DeviceTurn(id: request.taskID, chat: request.scope.chatID,
                              origin: request.deviceID, host: hostID, target: conflict ? nil : target,
                              action: nil, clarify: conflict, cloud: cloud)
        turn.initiatorInfo = local ? hostInfo : sender ?? initiator?.description
        turn.hostInfo = hostInfo
        if let target = turn.target, let profile = board.uniqueProfile(target) {
            turn.targetInfo = profile.description
            turn.fileSupported = profile.version == 1
            if profile.online, let grant = profile.grant,
               grant.workspace == request.scope.workspaceID, grant.device == profile.id,
               grant.area == request.scope.areaID, grant.project == request.scope.projectID {
                turn.grantVersion = grant.version
            }
        }
        return turn
    }

    func validated(_ basis: FileBasis, in state: ServerState, board: DeviceBoard,
                   requiresOnline: Bool = false) throws -> FolderGrant {
        try state.requireDeviceParticipant(basis.origin)
        try state.requireDeviceParticipant(basis.caller)
        try state.requireDeviceParticipant(basis.target)
        guard basis.workspace == state.workspaceID, basis.expires > .now,
              let run = state.runs.first(where:{ $0.id == basis.run }), run.status != .cancelled, run.status != .failed,
              let chat = state.app.chats.first(where:{ $0.id == run.chatID && $0.archivedAt == nil }),
              chat.approval?.version == basis.policy,
              let pin = state.context.requests[basis.run], pin.deviceID == basis.origin,
              pin.scope.areaID == chat.areaID, pin.scope.projectID == chat.projectID,
              let profile = board.uniqueProfile(basis.target), profile.version == 1,
              let grant = profile.grant, grant.matches(chat), grant.workspace == basis.workspace,
              grant.id == basis.resource, grant.device == basis.target, grant.version == basis.generation
        else { throw Abort(.conflict,reason:"Review file access and the target again.") }
        if requiresOnline, !profile.online { throw Abort(.forbidden) }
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
