import AidesCore
import Foundation
import Vapor

extension DeviceBoard {
    mutating func advanceAccess() {
        accessSequence = (accessSequence ?? 0) + 1
    }

    func needsDeviceRefresh(in state: ServerState) -> Bool {
        if aliases?.count != state.app.devices.count { return true }
        return profiles.contains { profile in
            guard let request = profile.folderRequest else { return false }
            return !request.isCurrent(in: state)
        }
    }

    mutating func refreshDevices(in state: ServerState) {
        if aliases == nil { aliases = [] }
        for device in state.app.devices where aliases?.contains(where: { $0.id == device.id }) != true {
            let legacy = uniqueProfile(device.id)?.alias ?? ""
            storeAlias(DeviceAlias(device.id, value: legacy))
        }
        for i in profiles.indices {
            if let request = profiles[i].folderRequest, !request.isCurrent(in: state) {
                cancelFolder(at: i)
            }
        }
    }

    mutating func cancelFolder(at i: Int) {
        profiles[i].folderRequest = nil
        profiles[i].folderRevision = UUID()
        advanceAccess()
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

    func editFolder(_ input: DeviceCall, device: UUID, board: inout DeviceBoard, state: ServerState) throws {
        guard let edit = input.edit, input.profile == nil, input.target == nil, input.localProof == nil,
              input.conditionalHostProof == nil, input.systemDelivery == nil, input.aliasRevision == nil,
              input.source == nil, input.name == nil, input.data == nil, input.decision == nil,
              input.pageQuery == nil, input.pageID == nil, input.page == nil, input.grant == nil,
              input.run == nil, input.operation == nil, input.artifact == nil, input.dispatch == nil,
              input.index == nil, input.digest == nil, input.outcome == nil,
              (edit.action == .publishFolder) == (edit.folder != nil),
              edit.action.requiresOnlineTarget == (edit.chat != nil),
              edit.chat != nil || (edit.area == nil && edit.project == nil)
        else { throw Abort(.badRequest) }
        try state.requireDeviceParticipant(edit.target)
        guard let i = board.uniqueProfileIndex(edit.target),
              edit.revision == board.profiles[i].folderRevision else { throw Abort(.conflict) }
        var profile = board.profiles[i]
        if edit.action.requiresOnlineTarget, !profile.online { throw Abort(.serviceUnavailable) }
        let previous = profile.grant
        switch edit.action {
        case .clearFolder:
            guard profile.grant != nil else { throw Abort(.conflict) }
            profile.grant = nil
            profile.folderRequest = nil
        case .cancelFolder:
            guard profile.folderRequest != nil else { throw Abort(.conflict) }
            profile.folderRequest = nil
        case .requestFolder, .publishFolder:
            guard let chat = state.app.chats.first(where: { $0.id == edit.chat && $0.archivedAt == nil }),
                  chat.areaID == edit.area, chat.projectID == edit.project,
                  try state.chatArea(chat.areaID, projectID: chat.projectID) == chat.areaID
            else { throw Abort(.conflict) }
            if let grant = edit.folder {
                guard device == edit.target, grant.version == edit.revision, grant.matches(chat)
                else { throw Abort(.forbidden) }
                if let request = profile.folderRequest {
                    try state.requireDeviceParticipant(request.requester)
                    guard request.expires > .now, request.matches(chat) else { throw Abort(.conflict) }
                }
                try validateInventory(grant, workspace: input.workspace, device: device, in: state)
                profile.grant = grant
                profile.folderRequest = nil
            } else {
                guard edit.target != device, profile.folderRequest == nil else { throw Abort(.conflict) }
                profile.folderRequest = FolderRequest(requester: device, chat: chat)
            }
        }
        profile.folderRevision = UUID()
        board.profiles[i] = profile
        board.advanceAccess()
        if profile.grant != previous { board.invalidate(edit.target, targetOnly: true) }
    }
}
