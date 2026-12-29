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
        if host == id { host = profiles.first { $0.id != id && $0.verifiedHost == true }?.id }
        profiles.removeAll { $0.id == id }
        aliases?.removeAll { $0.id == id }
        for i in profiles.indices where profiles[i].access?.pending?.requester == id {
            cancelFolder(at: i)
        }
        advanceAccess()
        invalidate(id)
    }

    mutating func storeAlias(_ alias: DeviceAlias) {
        aliases?.removeAll { $0.id == alias.id }
        aliases?.append(alias)
        if let i = profiles.firstIndex(where: { $0.id == alias.id }) {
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
              input.pageQuery == nil, input.accessVersion == nil, input.grant == nil, input.data == nil
        else { throw Abort(.badRequest) }
        try state.requireDeviceParticipant(target)
        guard let current = board.aliases?.first(where: { $0.id == target }),
              current.revision == revision, value != current.value else { throw Abort(.conflict) }
        board.storeAlias(DeviceAlias(target, value: value, editor: device))
    }

    // A complete first-person statement can precede an independent
    // request. Only discard that one occurrence for device routing.
    // All source, method and operation checks still see the original.
    private static func reportsOwnActivity(_ text: String) -> Bool {
        guard let end = text.firstIndex(where: { "。.\n，,".contains($0) }) else { return false }
        let first = text[..<end].trimmingCharacters(in: .whitespaces)
        let rest = text[text.index(after: end)...].trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rest.isEmpty, FileAction.intent(rest) == nil else { return false }
        // A comma can also join the object to a request for action.
        // Only a separate read can follow it in this interpretation.
        if "，,".contains(text[end]),
           !rest.contains(/^(?:请|帮我|帮忙|麻烦)?(?:查|核对|找出|确认|看)|^(?:please )?(?:find|check|look up)\b/) { return false }
        let subject = first.prefixMatch(of: /(?:我(?:们)?正?在整理|(?:i|we) organize\s+)/)
        guard let subject else { return false }
        let object = first[subject.range.upperBound...].trimmingCharacters(in: .whitespaces)
        return object.wholeMatch(of: /[\p{L}\p{N} _-]{1,96}/) != nil &&
            !object.contains(/[请你您]|\b(?:you|please)\b/) && FileAction.intent(object) == nil
    }

    // A condition against a future save is not an instruction to save.
    // The same ordering check used by the list gateway must account for
    // the complete policy; the remaining question must stand on its own.
    private static func constrainsSave(_ text: String) -> Bool {
        guard let read = ReadOrder.independentRead(text),
              FileAction.intent(read) == nil, !ReadOrder.pending(RecallPolicy.direct(text)),
              case let .bound(intent)? = TitleReadIntent.scalar(read, lists: []),
              intent.presence || intent.column != nil, !intent.recordAction else { return false }
        switch intent.source {
        case .collection: return true
        case let .named(names,_): return names.count == 1
        default: return false
        }
    }

    func resolveTurn(_ request:ContextRequest,text:String,selected:UUID?,cloud:Bool,
                     sender:DeviceDescription? = nil, hostInfo:DeviceDescription = .current,
                     in state:ServerState) throws -> DeviceTurn {
        let board = state.devices ?? DeviceBoard()
        var action = FileAction.intent(text)
        if let selected { try state.requireDeviceParticipant(selected) }
        var matches = Set<UUID>()
        if let selected { matches.insert(selected) }
        let initiator = board.profiles.first { $0.id == request.deviceID }
        // A previous proof does not appoint the sender as the current host.
        let hostID = board.host
        let local = hostID == request.deviceID
        // A mention of the host in ordinary conversation is not a file request.
        let q = action != nil || selected != nil || request.projectWork != nil ? text.lowercased() : ""
        let here = ["这台电脑","我现在的电脑","本机","这台 mac","this mac","this computer","my current computer"].contains(where:q.contains)
        let bound = request.projectWork != nil && action != .save
        let host = ["主机","workspace host","the host"].contains(where:q.contains) || bound
        if here { matches.insert(request.deviceID) }
        if host, let hostID { matches.insert(hostID) }
        if action != nil {
            // Registered names alone never nominate a device. If the same label
            // is visible twice, require an explicit stable choice within that group.
            var labels = [String: Set<UUID>]()
            var mentioned = Set<String>()
            for device in state.app.devices {
                let alias = board.aliases?.first { $0.id == device.id }?.value ??
                    board.profiles.first { $0.id == device.id }?.alias ?? ""
                let label = (alias.isEmpty ? device.name.trimmingCharacters(in: .whitespacesAndNewlines) : alias)
                    .lowercased()
                labels[label, default: []].insert(device.id)
                if !alias.isEmpty, q.contains(label) { mentioned.insert(label) }
            }
            for label in mentioned {
                let candidates = labels[label] ?? []
                if let selected, candidates.contains(selected) { continue }
                matches.formUnion(candidates)
            }
        }
        // Only unbound text before freezing the device scope.
        // Explicit targets, paths, aliases and mixed requests retain their checks.
        if action == .organize || action == .save, matches.isEmpty, !host, !here,
           request.projectWork == nil, request.handoffDigest == nil,
           request.sensitiveReply == nil, state.pendingChatAttachments?[request.taskID] == nil,
           q.range(of: #"桌面|磁盘|硬盘|下载|电脑|设备|路径|[/\\]|\.[a-z0-9]{1,12}\b|\b(?:desktop|downloads?|drive|disk|device|computer|mac|pc)\b"#,
                   options: .regularExpression) == nil {
            let document = #"文件|文档|目录|\b(?:files?|folders?|director(?:y|ies)|documents?)\b"#
            let mentionsDocument = q.range(of: document, options: .regularExpression) != nil
            let localChat = !cloud && request.selection == nil
            if let choice = request.selection, choice.lookup, !choice.limitedToMessage,
               !mentionsDocument,
               (action == .organize && Self.reportsOwnActivity(q)) ||
                (cloud && action == .save && Self.constrainsSave(text)),
               state.bindings?.contains(where: {
                   $0.kind == .connector && $0.area == request.scope.areaID && choice.approved.contains($0.id)
               }) == true {
                action = nil
            } else if localChat, action == .organize, !mentionsDocument {
                let other = q.replacingOccurrences(of: "整理", with: " ").replacingOccurrences(of: "organize", with: " ")
                if FileAction.intent(other) == nil { action = nil }
            } else if localChat, action == .save, FileAction.onlyReportsCompletedSave(q) {
                // A catalog in a separate completed statement need not be
                // the object of the save. Require a full sentence boundary
                // and no action in that statement. Paths stay global above.
                let done = #"^\s*(?:[\p{Han}&&[^请你您]]{1,24}已[\p{Han}&&[^请你您]]{1,16}|(?:the|my|our) [a-z ]{1,40} (?:was|were|has been|have been) [a-z]+ed)\s*$"#
                if !mentionsDocument || q.split(whereSeparator: { "。.\n".contains($0) }).allSatisfy({ sentence in
                    let s = String(sentence)
                    return s.range(of: document, options: .regularExpression) == nil ||
                        (FileAction.intent(s) == nil && s.range(of: done, options: .regularExpression) != nil)
                }) {
                    action = nil
                }
            } else if localChat, !mentionsDocument {
                // A single attributed quotation at the end can describe
                // a notice. Never remove an action outside the quotation
                // or infer that the described operation actually happened.
                let marker = "\u{FFFC}"
                let direct = RecallPolicy.direct(q, quoteMarker: marker)
                if direct != q, FileAction.intent(direct) == nil {
                    let attribution = #"[\p{Han}&&[^请你您]]{1,20}(?:写着|显示)|(?:the|this|my) [a-z ]{1,32} reads"#
                    let notice = #"(?:^|[。.\n])\s*(?:\#(attribution))\s*[:：]?\s*\#(marker)\s*[。.]?\s*$"#
                    if LookupScope(q) == .messageOnly ||
                        (!q.contains(marker) && direct.components(separatedBy: marker).count == 2 &&
                         direct.range(of: notice, options: .regularExpression) != nil) {
                        action = nil
                    }
                }
            }
        }
        // For a named owner Area or selected original, the host must first
        // resolve a unique signed file. No device permission is inferred here.
        // Explicit targets and ambiguous aliases keep their ordinary meaning.
        var ownerLookup = false
        if action == .rename, matches.isEmpty, !host, request.handoffDigest == nil,
           let intent = try? AreaHandoffIntent.parse(text, areas: state.app.areas),
           case .rename = intent.action {
            let selected = request.selection?.workspaceSources ?? []
            let owner = selected.count == 1 && selected.first?.kind == .file ? selected.first?.area : intent.area
            ownerLookup = owner != nil && owner != request.scope.areaID
        }
        // "Create folder" also names a general device action. An exact,
        // standalone project-directory directive uses its existing binding
        // instead. Add that target to the candidates (never replace a user
        // choice or an ambiguous alias), and do not offer a second writer.
        let projectDirectory: Bool
        if action == .folder, ChatProjection.projectEditEnabled,
           request.handoffDigest == nil, request.sensitiveReply == nil,
           request.selection?.canvasRevision == nil, request.projectWork == nil,
           let project = request.scope.projectID, let grant = state.editFolders?[project],
           grant.project == project, grant.workspace == request.scope.workspaceID, grant.area == request.scope.areaID,
           ProjectEditDirective.parse(text)?.directoryPath != nil {
            matches.insert(grant.grantor)
            projectDirectory = true
        } else {
            projectDirectory = false
        }
        // A bound project can run on the server without a registered desktop.
        let clarify = matches.count > 1 || (host && hostID == nil && (!bound || !matches.isEmpty)) ||
            (action != nil && !bound && matches.isEmpty && !ownerLookup)
        var turn = DeviceTurn(id:request.taskID,chat:request.scope.chatID,origin:request.deviceID,host:hostID,
                              target:clarify ? nil : matches.first,action:projectDirectory ? nil : action,
                              clarify:clarify,cloud:cloud)
        turn.initiatorInfo = local ? hostInfo : sender ?? initiator?.description
        turn.hostInfo = hostInfo
        if let profile = board.profiles.first(where: { $0.id == turn.target }) {
            turn.targetInfo = profile.description
            turn.fileSupported = profile.version == 1
            if profile.available, let grant = profile.grant,
               grant.workspace == request.scope.workspaceID, grant.device == profile.id,
               grant.area == request.scope.areaID, grant.project == request.scope.projectID {
                turn.grantVersion = grant.version
            }
        }
        return turn
    }

    func validated(_ basis:FileBasis, in state:ServerState, board:DeviceBoard) throws -> FolderGrant {
        try state.requireDeviceParticipant(basis.origin)
        try state.requireDeviceParticipant(basis.caller)
        try state.requireDeviceParticipant(basis.target)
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
