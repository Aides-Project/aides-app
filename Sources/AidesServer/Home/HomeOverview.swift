import AidesCore
import Foundation

/// A transient projection, never a replay of the original conversation. Only
/// the identity and version travel with a turn. Offsets are disposable hints.
struct HomeOverviewTask: Sendable {
    let reference: HomeAgentTaskReference
    let authorization: String
    let offset: Int
    let status: WorkStatus
    let updated: Date
    let title: String?
    let project: String?
    let area: String?
    let origin: String?
    let target: String?

    var names: [String] { [title, project, area, origin, target].compactMap { $0 } }

    static func label(_ value: String?) -> String? {
        guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !value.isEmpty, value.count <= 96, value.utf8.count <= 256,
              UUID(uuidString: value) == nil, CloudBoundary.classify(value) == .ordinary,
              value.range(of: #"[\p{C}@/\\<>]"#, options: .regularExpression) == nil
        else { return nil }
        return value
    }
}

extension ServerState {
    func homeRunOffset(_ task: UUID) -> Int? {
        if let offset = context.homeRunOffsets[task], runs.indices.contains(offset), runs[offset].id == task {
            return offset
        }
        return runs.lastIndex { $0.id == task }
    }

    func homeOverviewValid(_ tasks: [HomeAgentTaskReference], device: UUID, now: Date) -> Bool {
        var checked: [UUID: HomeAgentTaskReference] = [:]
        return tasks.allSatisfy { pin in
            if let prior = checked[pin.taskID] { return prior == pin }
            checked[pin.taskID] = pin
            guard let offset = homeRunOffset(pin.taskID), runs[offset].chatID == pin.chatID,
                  runs[offset].inputMessageID == pin.messageID else { return false }
            return homeOverviewTask(at: offset, device: device, now: now)?.reference == pin
        }
    }

    func homeOverviewDeviceName(_ id: UUID) -> String? {
        let alias = devices?.aliases?.first { $0.id == id }?.value
            ?? devices?.profiles.first { $0.id == id }?.alias
        let fallback = app.devices.first { $0.id == id }?.name
        return HomeOverviewTask.label(alias?.isEmpty == false ? alias : fallback)
    }

    /// Resolve the accepted input and the initiating device again even when a
    /// previous turn already named the task. Never use chat proximity or the
    /// text of an error to infer a receipt, a decision, or a device action.
    func homeOverviewTask(at offset: Int, device: UUID, now: Date) -> HomeOverviewTask? {
        let run = runs[offset]
        guard let workspaceID, (try? requirePairedDevice(device)) != nil,
              let request = context.requests[run.id], request.scope.workspaceID == workspaceID,
              (try? requirePairedDevice(request.deviceID)) != nil,
              (try? request.steering.validateDevices(in: self)) != nil, !request.steering.excludesHistory,
              request.sensitiveReply == nil, request.needsNewApproval != true,
              context.traces[run.id]?.restricted != true,
              request.handoffDigest == nil, request.selection?.messageOnly != true,
              request.selection?.selectedOnly != true, request.selection?.workspaceSources?.isEmpty != false,
              request.basis?.isolated != true, request.basis?.attachmentDigest == nil,
              context.mail[run.id] == nil, pendingChatAttachments?[run.id] == nil,
              context.forgotten[run.inputMessageID] == nil,
              includesOriginal(run.inputMessageID, through: request.cutoff),
              let chat = app.chats.first(where: { $0.id == run.chatID && $0.archivedAt == nil }),
              let scope = try? resolve(chat), request.accepts(scope),
              scope.path.allSatisfy({ disabledMemory?.contains($0) != true }),
              let input = try? run.acceptedInput(in: chat, request: request),
              input.message.privateReplyExpiry == nil, input.message.attachments?.isEmpty != false,
              input.message.notificationKind == nil, CloudBoundary.classify(input.message.text) == .ordinary
        else { return nil }
        if let area = scope.areaID, components.pausedAreas?.contains(area) == true { return nil }
        if let turn = request.deviceTurn {
            guard turn.origin == request.deviceID, turn.chat == chat.id,
                  [turn.host, turn.target].compactMap({ $0 }).allSatisfy({ id in
                      (try? requirePairedDevice(id)) != nil
                  }) else { return nil }
        }

        // Pending approvals inherit the original per-device review proof and
        // deadline. Callers also pin the corresponding visible Home item.
        var review: String?
        if run.status == .waiting {
            guard let source = homeTask(run, for: device, now: now) else { return nil }
            review = source.version
        } else {
            guard run.status != .waitingApproval, request.projectWork == nil, request.editIntent == nil,
                  request.deviceTurn?.action == nil, run.hadComponentReview != true else { return nil }
            let trace = context.traces[run.id]
            guard trace?.localHistory == nil, trace?.localMemory == nil else { return nil }
            if run.status == .completed {
                guard let revision = trace?.completedAtRevision, revision <= app.revision,
                      chat.messages.indices.contains(input.index + 1) else { return nil }
                let reply = chat.messages[input.index + 1]
                guard reply.id == run.id, reply.role == .assistant, reply.privateReplyExpiry == nil,
                      reply.notificationKind == nil, reply.attachments?.isEmpty != false else { return nil }
            }
        }

        let title = HomeOverviewTask.label(chat.title)
        let area = HomeOverviewTask.label(app.areas.first { $0.id == scope.areaID }?.name)
        let project = HomeOverviewTask.label(app.projects.first { $0.id == scope.projectID }?.name)
        let origin = homeOverviewDeviceName(request.deviceID)
        let target = request.deviceTurn?.target.flatMap(homeOverviewDeviceName)
        let proof: [String] = [
            workspaceID.uuidString, device.uuidString, run.id.uuidString, run.chatID.uuidString,
            run.inputMessageID.uuidString, run.inputDigest, run.status.rawValue,
            String(Int(run.updatedAt.timeIntervalSince1970)), request.attemptID?.uuidString ?? "",
            String(request.steering.sequence), request.deviceID.uuidString, request.deviceTurn?.target?.uuidString ?? "",
            scope.projectID?.uuidString ?? "", scope.areaID?.uuidString ?? "", review ?? "",
            title ?? "", project ?? "", area ?? "", origin ?? "", target ?? ""
        ]
        // A queue claim, retry, changed title or new status can change the
        // displayed version. None can convert a different request, viewer,
        // device, scope or accepted context into a continuation of this task.
        let access: [String] = [
            workspaceID.uuidString, device.uuidString, run.id.uuidString, chat.id.uuidString,
            run.inputMessageID.uuidString, run.inputDigest, request.deviceID.uuidString,
            scope.projectID?.uuidString ?? "", scope.areaID?.uuidString ?? "",
            request.deviceTurn?.host?.uuidString ?? "", request.deviceTurn?.target?.uuidString ?? "",
            request.modelID.uuidString, request.connectionID?.uuidString ?? "",
            String(request.credentialRevision ?? -1), String(request.cutoff), String(request.scope.revision),
            String(contextVisibility?[run.inputMessageID] ?? -1),
            request.basis?.originDigest ?? "", request.basis?.selectionDigest ?? "",
            request.basis?.deviceDigest ?? "", run.operationSeal ?? "", run.editSeal ?? ""
        ]
        guard let version = try? TaskBasis.fingerprint(proof),
              let authorization = try? TaskBasis.fingerprint(access + [request.steering.editStamp() ?? ""])
        else { return nil }
        let pin = HomeAgentTaskReference(chatID: chat.id, taskID: run.id, messageID: run.inputMessageID,
                                         version: version)
        return HomeOverviewTask(reference: pin, authorization: authorization, offset: offset,
                                status: run.status, updated: run.updatedAt,
                                title: title, project: project, area: area, origin: origin, target: target)
    }
}
