import AidesCore
import Foundation

extension ServerState {
    /// The two sets are acceleration hints only. A stale entry can never grant
    /// access or make a decision actionable after the source changed.
    func homeFacts(for device: UUID, now: Date, shared: [HomeCandidate]? = nil) -> [HomeCandidate] {
        guard workspaceID != nil, (try? requirePairedDevice(device)) != nil else { return [] }
        var result = shared ?? homeSharedFacts(now: now)
        if handoffs?.records.isEmpty == false {
            for index in homeWaitingIndices where runs.indices.contains(index) {
                let run = runs[index]
                if run.handoffID != nil, let review = homeTask(run, for: device, now: now) {
                    result.append(review)
                }
            }
        }
        let pages = context.homePageReviews ?? Set(components.receipts.keys)
        for id in pages {
            if let review = homePage(id, for: device, now: now) { result.append(review) }
        }
        if context.homeDependencyIDs?.isEmpty == false {
            result.append(contentsOf: homeDependencyFacts(for: device, now: now))
        }
        return result.sorted { $0.id < $1.id }
    }

    private var homeWaitingIndices: Set<Int> {
        context.homeWaiting ?? Set(runs.indices.filter { runs[$0].status == .waiting })
    }

    /// Only workspace-visible task status and managed automations are common.
    /// Check the original requester once. Per-device calendars, page proofs,
    /// restricted handoffs and the final read remain outside this shared pass.
    func homeSharedFacts(now: Date) -> [HomeCandidate] {
        var result = homeWaitingIndices.compactMap { index -> HomeCandidate? in
            guard runs.indices.contains(index), runs[index].handoffID == nil,
                  let request = context.requests[runs[index].id],
                  var item = homeTask(runs[index], for: request.deviceID, now: now) else { return nil }
            let queue = homeBlockedQueue(runs[index], for: request.deviceID)
            item.relatedTasks = queue.compactMap { $0.display.queuedTaskID }
            item.blockedCount = queue.count
            if let message = homeQueuedMessage(runs[index], queue: queue) {
                item.version += "/pending/" + message.version
                item.queuedMessageID = message.id
            }
            if item.blockedCount > 0 { item.version += "/queue/\(item.blockedCount)" }
            return item
        }
        result.append(contentsOf: homeAutomationFacts(now: now))
        return result
    }

    /// An accepted turn can be valid in its own chat yet unavailable to Home.
    /// Apply this same ceiling to both sides of handoffs and to queued work.
    /// The handoff's host-approved connector is distinct from a one-turn source.
    func homeFactGrant(_ run: Run, in chat: Chat) -> ResolvedScope? {
        guard run.chatID == chat.id, chat.archivedAt == nil, let request = context.requests[run.id],
              request.origin == run.inputMessageID, request.taskID == run.id, request.scope.chatID == chat.id,
              request.modelID == run.modelID,
              request.scope.workspaceID == workspaceID, request.needsNewApproval != true,
              request.sensitiveReply == nil, request.selection?.limitedToMessage != true,
              request.selection?.selectedOnly != true, request.selection?.workspaceSources?.isEmpty != false,
              request.selection?.reference == nil, request.basis?.isolated != true,
              request.basis?.recall?.excludesHistory != true, request.basis?.attachmentDigest == nil,
              context.mail[run.id] == nil, pendingChatAttachments?[run.id] == nil,
              context.forgotten[run.inputMessageID] == nil,
              includesOriginal(run.inputMessageID, through: request.cutoff),
              (try? requirePairedDevice(request.deviceID)) != nil,
              let scope = try? resolve(chat), request.accepts(scope) else { return nil }
        if let area = scope.areaID, components.pausedAreas?.contains(area) == true { return nil }
        if let turn = request.deviceTurn {
            guard turn.origin == request.deviceID, turn.chat == chat.id else { return nil }
            for id in [turn.host, turn.target].compactMap({ $0 }) {
                guard (try? requirePairedDevice(id)) != nil else { return nil }
            }
        }
        return scope
    }

    /// A surviving grant alone never permits even classifying the original
    /// message or steering text. Check the entire scope before either read.
    func homeFactScope(_ run: Run, in chat: Chat) -> (scope: ResolvedScope, inputIndex: Int)? {
        guard let scope = homeFactGrant(run, in: chat), !homeMemoryPaused(scope),
              let request = context.requests[run.id], !request.steering.excludesHistory,
              let accepted = try? run.acceptedInput(in: chat, request: request) else { return nil }
        let input = accepted.message
        guard input.privateReplyExpiry == nil, input.attachments?.isEmpty != false,
              input.notificationKind == nil, CloudBoundary.classify(input.text) == .ordinary,
              (try? request.steering.validateDevices(in: self)) != nil else { return nil }
        return (scope, accepted.index)
    }

    func homeTask(_ run: Run, for device: UUID, now: Date) -> HomeCandidate? {
        guard run.status == .waiting, (try? requirePairedDevice(device)) != nil,
              !homeTaskPaused(run.id),
              let request = context.requests[run.id], let attempt = request.attemptID,
              let chat = app.chats.first(where: { $0.id == run.chatID }),
              let scope = homeFactScope(run, in: chat)?.scope else { return nil }

        // Review checks the operation grant. Proactive visibility also requires
        // the original turn and its device restriction, even on the target chat.
        if let id = run.handoffID {
            guard let record = handoffs?.records[id], record.id == id, record.status == .awaitingApproval,
                  record.targetTaskID == run.id, record.deviceID == request.deviceID,
                  !record.proposal.source.localOnly || record.deviceID == device,
                  let origin = homeRunOffset(record.sourceTaskID),
                  let source = app.chats.first(where: { $0.id == record.sourceChatID }),
                  homeFactScope(runs[origin], in: source) != nil else { return nil }
        }

        // A waiting run alone is not proof of a live approval. In particular,
        // never downgrade an expired or revoked component review to a generic
        // request to take action.
        let key = "task/\(run.id)/\(attempt)"
        if run.error == "componentApproval" {
            guard let (id, row) = try? componentReview(run.id, device: device),
                  row["operationID"]?.uuid == id, row["task"]?.uuid == run.id,
                  let deadline = homeReviewDeadline(row, now: now),
                  let digest = row["digest"]?.stringValue else { return nil }
            return HomeCandidate(id: "\(key)/\(id)", version: digest, kind: .approval,
                                 chatID: chat.id, taskID: run.id, areaID: scope.areaID, projectID: scope.projectID,
                                 receiptID: id, expiresAt: deadline,
                                 relatedTasks: run.handoffID.flatMap { handoffs?.records[$0] }.map { [$0.sourceTaskID] } ?? [])
        }

        // The check and edit journals, not the text of an error, own their
        // approval and expiry details. Offer only a link back to the task.
        guard homeProjectGrantRetained(request, in: chat) else { return nil }
        guard run.error != "componentUnknown", request.handoffDigest == nil else { return nil }
        return HomeCandidate(id: key, version: request.followUps?.last?.requestID.uuidString ?? attempt.uuidString,
                             kind: .waiting, chatID: chat.id, taskID: run.id,
                             areaID: scope.areaID, projectID: scope.projectID,
                             interrupted: run.error == Self.interruptedReplyReason)
    }

    func homeProjectGrantRetained(_ request: ContextRequest, in chat: Chat) -> Bool {
        if request.projectWork != nil, (try? Policy().current(request, in: self)) == nil { return false }
        if let edit = request.editIntent {
            guard let grant = editFolders?[edit.project], grant.workspace == workspaceID,
                  grant.area == edit.area, grant.grantor == edit.target, grant.binding.revision == edit.revision,
                  edit.setting == chat.approval, (try? requirePairedDevice(grant.grantor)) != nil else { return false }
        }
        return true
    }

    private func homePage(_ id: UUID, for device: UUID, now: Date) -> HomeCandidate? {
        guard let workspaceID, let row = components.receipts[id], let page = row["page"]?.uuid,
              let area = row["area"]?.uuid, let version = row["pageVersion"]?.intValue,
              let grant = row["pageGrant"]?.stringValue, let digest = row["digest"]?.stringValue,
              let deadline = homeReviewDeadline(row, now: now) else { return nil }
        var lookup: [String: CJ] = ["workspaceID": .id(workspaceID), "area": .id(area),
                                     "binding": .id(page), "version": .int(version)]
        lookup["project"] = row["project"]
        // Reuse the exact review check, including project, execution device,
        // retained source, original arguments and binding generations. Neither
        // the review details nor the per-device approval proof leave this call.
        guard (try? reviewPage(id, payload: .object(lookup), device: device)) != nil else { return nil }
        return HomeCandidate(id: "page/\(id)", version: "\(grant)/\(digest)", kind: .approval,
                             areaID: area, projectID: row["project"]?.uuid, pageID: page,
                             receiptID: id, expiresAt: deadline)
    }

    static func homeApprovalDeadline(issuedAt stamp: Int) -> Date {
        Date(timeIntervalSince1970: Double(stamp) + OperationLimits.approvalLifetime)
    }

    func homeReviewDeadline(_ row: CJ, now: Date) -> Date? {
        guard row["status"] == .string("waiting"), row["approved"] == nil,
              row["mail"] == nil, row["driveView"] == nil, row["gmailView"] == nil,
              row["serviceView"] == nil, row["draftView"] == nil, row["modelTask"] == nil,
              let binding = row["binding"]?.uuid,
              let stamp = row["timestamp"]?.intValue, Double(stamp) <= now.timeIntervalSince1970 else { return nil }
        if let executor = row["executionDevice"]?.uuid, (try? requirePairedDevice(executor)) == nil { return nil }
        var deadline = Self.homeApprovalDeadline(issuedAt: stamp)
        for source in [binding, row["page"]?.uuid].compactMap({ $0 }) {
            let settings = components.settings[source]
            if let expiry = settings?["expires"]?.intValue {
                deadline = min(deadline, Date(timeIntervalSince1970: Double(expiry)))
            }
            if let connection = settings?["connection"]?.uuid {
                guard accountState(connection) == .active else { return nil }
                if let expiry = components.connections[connection]?["expiresAt"]?.intValue {
                    deadline = min(deadline, Date(timeIntervalSince1970: Double(expiry)))
                }
            }
        }
        return now < deadline ? deadline : nil
    }
}
