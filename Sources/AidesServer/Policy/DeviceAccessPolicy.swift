import AidesCore
import Foundation
import Vapor

extension DeviceBoard {
    mutating func advanceAccess() {
        accessSequence = (accessSequence ?? 0) + 1
    }

    func needsAccessRefresh(in state: ServerState) -> Bool {
        if aliases?.count != state.app.devices.count { return true }
        return profiles.contains { profile in
            guard let access = profile.access else { return true }
            guard let request = access.pending else { return false }
            return !request.isCurrent(in: state)
        }
    }

    mutating func refreshAccess(in state: ServerState) {
        if aliases == nil { aliases = [] }
        for device in state.app.devices where aliases?.contains(where: { $0.id == device.id }) != true {
            let legacy = profiles.first { $0.id == device.id }?.alias ?? ""
            storeAlias(DeviceAlias(device.id, value: legacy))
        }
        for i in profiles.indices {
            if profiles[i].access == nil {
                profiles[i].access = DeviceAccess(managed: false)
                advanceAccess()
            }
            if let request = profiles[i].access?.pending, !request.isCurrent(in: state) {
                cancelFolder(at: i)
            }
        }
    }

    mutating func cancelFolder(at i: Int) {
        profiles[i].access?.pending = nil
        profiles[i].access?.fileVersion = UUID()
        advanceAccess()
    }

    /// Only the first upgrade migrates a matching existing grant. After that,
    /// registration updates liveness and identity, never authority. A legacy
    /// client may maintain its old grants until a workspace device revokes one.
    mutating func registerAccess(_ profile: inout DeviceProfile, previous: DeviceProfile?, managed: Bool) {
        var access = previous?.access ?? DeviceAccess(managed: false)
        let upgraded = managed && !access.managed
        if access.managed || access.monitorEditor != nil || managed {
            if upgraded, access.monitorEditor == nil, previous?.systemGrant != profile.systemGrant {
                profile.systemGrant = nil
            } else {
                profile.systemGrant = previous?.systemGrant
            }
        }
        if access.managed || access.fileEditor != nil || managed {
            profile.enabled = previous?.enabled == true
            profile.grant = previous?.grant
        }
        // A pre-upgrade client cannot take over a managed target or resurrect
        // an old bookmark by posting its local defaults after a downgrade.
        if access.managed && !managed {
            profile.enabled = false
            profile.grant = nil
            profile.systemGrant = nil
            access.fileEditor = profile.id
            access.monitorEditor = profile.id
            access.pending = nil
        }
        if access.managed != managed || profile.systemGrant != previous?.systemGrant {
            access.monitorVersion = UUID()
            advanceAccess()
        }
        if access.managed != managed || profile.enabled != previous?.enabled || profile.grant != previous?.grant {
            access.fileVersion = UUID()
            advanceAccess()
        }
        access.managed = managed
        profile.access = access
    }
}

private extension FolderRequest {
    func isCurrent(in state: ServerState) -> Bool {
        expires > .now && state.app.devices.contains { $0.id == requester } &&
            state.app.chats.contains(where: matches)
    }
}

extension Policy {
    func validateInventory(_ grant: FolderGrant, workspace: UUID, device: UUID, in state: ServerState) throws {
        guard grant.device == device, grant.workspace == workspace,
              FileAction.leaf(grant.label), grant.listing.count <= 64,
              (0...4096).contains(grant.offset), grant.offset.isMultiple(of: 64),
              try JSONEncoder().encode(grant).count < 80_000,
              grant.listing.allSatisfy({ entry in
                  guard let names = entry.conflicts else { return true }
                  return entry.directory && names.count <= 64 && names.allSatisfy(FileAction.leaf)
              }),
              Set(grant.listing.map(\.name)).count == grant.listing.count,
              grant.listing.allSatisfy({ FileAction.leaf($0.name) && $0.stamp.utf8.count == 64 &&
                  $0.stamp.allSatisfy(\.isHexDigit) }),
              state.app.chats.contains(where: { grant.matches($0) && $0.archivedAt == nil })
        else { throw Abort(.forbidden) }
    }

    func editAccess(_ input: DeviceCall, device: UUID, board: inout DeviceBoard, state: ServerState) throws {
        guard let edit = input.edit, input.profile == nil, input.target == nil, input.localProof == nil,
              input.source == nil, input.name == nil, input.data == nil, input.decision == nil,
              (edit.action == .publishFolder) == (edit.folder != nil),
              [.requestFolder, .publishFolder].contains(edit.action) == (edit.chat != nil)
        else { throw Abort(.badRequest) }
        try state.requireDeviceParticipant(edit.target)
        guard let i = board.profiles.firstIndex(where: { $0.id == edit.target }),
              var access = board.profiles[i].access else { throw Abort(.conflict) }
        var profile = board.profiles[i]
        guard edit.revision == (edit.action.monitoring ? access.monitorVersion : access.fileVersion)
        else { throw Abort(.conflict) }
        if edit.action.requiresOnlineTarget {
            guard access.managed else { throw Abort(.upgradeRequired) }
            guard profile.online else { throw Abort(.serviceUnavailable) }
        }
        let previous = profile.grant
        switch edit.action {
        case .monitorOn, .monitorOff:
            let enabled = edit.action == .monitorOn
            guard enabled != (profile.systemGrant != nil) else { throw Abort(.conflict) }
            profile.systemGrant = enabled ? UUID() : nil
            access.monitorEditor = device
            access.monitorVersion = UUID()
        case .filesOn:
            guard !profile.enabled, access.pending == nil else { throw Abort(.conflict) }
            profile.enabled = true
        case .filesOff, .clearFolder:
            guard edit.action == .filesOff ? profile.enabled : profile.grant != nil else { throw Abort(.conflict) }
            if edit.action == .filesOff { profile.enabled = false }
            profile.grant = nil
            access.pending = nil
        case .cancelFolder:
            guard access.pending != nil else { throw Abort(.conflict) }
            access.pending = nil
        case .requestFolder, .publishFolder:
            guard let chat = state.app.chats.first(where: { $0.id == edit.chat && $0.archivedAt == nil }),
                  chat.areaID == edit.area, chat.projectID == edit.project,
                  try state.chatArea(chat.areaID, projectID: chat.projectID) == chat.areaID
            else { throw Abort(.conflict) }
            if let grant = edit.folder {
                guard device == edit.target, grant.version == edit.revision, grant.matches(chat)
                else { throw Abort(.forbidden) }
                if let request = access.pending {
                    try state.requireDeviceParticipant(request.requester)
                    guard request.expires > .now, request.matches(chat) else { throw Abort(.conflict) }
                }
                try validateInventory(grant, workspace: input.workspace, device: device, in: state)
                profile.enabled = true
                profile.grant = grant
                access.fileEditor = access.pending?.requester ?? device
                access.pending = nil
            } else {
                guard edit.target != device, access.pending == nil else { throw Abort(.conflict) }
                access.pending = FolderRequest(requester: device, chat: chat)
            }
        }
        if !edit.action.monitoring {
            access.fileVersion = UUID()
            if [.filesOn, .filesOff, .clearFolder].contains(edit.action) { access.fileEditor = device }
        }
        profile.access = access
        board.profiles[i] = profile
        board.advanceAccess()
        if profile.grant != previous { board.invalidate(edit.target, targetOnly: true) }
    }
}
