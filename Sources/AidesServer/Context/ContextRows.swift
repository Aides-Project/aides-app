import AidesCore
import CryptoKit
import Foundation

// Codable synthesis omits these rows from the legacy one-row snapshot.
@propertyWrapper struct PrivateRows: Codable, Sendable {
    var wrappedValue: ContextRows
    init(wrappedValue: ContextRows) { self.wrappedValue = wrappedValue }
    init(from decoder: Decoder) throws { wrappedValue = ContextRows() }
    func encode(to encoder: Encoder) throws {}
}

extension KeyedDecodingContainer {
    func decode(_ type: PrivateRows.Type, forKey key: Key) -> PrivateRows {
        PrivateRows(wrappedValue: ContextRows())
    }
}

extension KeyedEncodingContainer {
    mutating func encode(_ value: PrivateRows, forKey key: Key) {}
}

struct ContextRows: Sendable {
    var details: WorkspaceDetails?
    // Selection previews are session-bound, expire, and cannot survive restart.
    var nameChoices = [UUID: NameChoice]()
    var sealedBotInbox: Data?
    var botSchedule: BotSchedule?
    var botPages = BotPageAccess()
    // In-memory invalidations and already-authorized samples. Never encode
    // these with stored messages, task receipts, or the synchronization log.
    var widgetSignals = [UUID: UUID]()
    var widgetSnapshots = [WidgetSnapshotKey: WidgetSnapshot]()
    // Ephemeral coverage markers. These are never encoded as context rows.
    let commandOutputs = CommandOutputCache()
    var gitPreviews = [UUID:[String:GitChatPreview]]()
    var fileHandoffPreviews = [UUID:ComponentFilePin]()
    var pendingChatCards = [UUID:[ChatCardRecord]]()
    var chatCards = [UUID:[ChatCardRecord]]()
    var artifacts = [UUID: ArtifactRecord]()
    var mail = [UUID:MailTurn]()
    var modelApprovals = [UUID:ModelTaskApproval]()
    var pageResults = [UUID:PageDecisionResult]()
    var contactOffers = [UUID:CardEmailOffer]()
    var serviceLinks = [UUID:ServiceLinkPermit]()
    var knowledgeFavorites = [UUID:KnowledgeFavoriteOffer]()
    var hubSpotCounters = HubSpotCounters()
    var bloggerTiles = [UUID:BloggerTile]()
    var metImages = [UUID:MetImagePermit]()
    var comparisonExports = [UUID:ComparisonExport]()
    var appleReviews = [UUID:AppleReview]()
    var driveChoices = [String:GoogleDriveChoiceLease]()
    var fileLocationTickets = FileLocationTickets()
    var copyApprovals = [UUID:FileCopyGrant]()
    var finalCoverage: (task: UUID, verified: Int, missing: Int)?
    // A transient hint for projecting this transaction's child usage.
    // The authoritative call and its stamps remain in the private ledger.
    var teamCharge: UUID?
    var operationChange: (revision: Int, run: UUID, action: ProjectAction)?
    var checkpointFailure: UUID?
    var taskStorage = TaskStorageFence()
    var appleChoices = [UUID:AppleSourceChoice]()
    let remoteEdits = RemoteEditRelay()
    var resourceChoices = [UUID:ResourceChoice]()
    // The old picker protocol has no issuer identity, so reject staging
    // files created before this process or the last host transition.
    var resourceHandoffFloor = Date.now
    var connectionHandoffFloors = [UUID:Date]()
    var replyRevision: Int?
    var followUpRevision: Int?
    // Rebuilt from the private request rows. Ordinary sends can reject a
    // reused follow-up key without rescanning every conversation.
    var followUpOwners = [FollowUpKey: UUID]()
    // Ephemeral indexes, rebuilt once at startup. Runs are append-only.
    var homeWaiting: Set<Int>?
    // Rebuilt once on open. Appending a research run updates this index in
    // the admission transaction. Every projection rechecks the live grant.
    var homeResearchOffsets: [Int] = []
    var homeRevision: Int?
    // Candidate for an empty sync commit, set only by a dedicated Home write.
    var homeWriteRevision: Int?
    var homeRunOffsets: [UUID: Int] = [:]
    var homeDependencyIDs: Set<UUID>?
    var homePageReviews: Set<UUID>?
    var transitions: (revision: Int, indices: Set<Int>)?
    var titleChange: (revision: Int, chatID: UUID, origin: UUID)?
    var requests: ContextTable<ContextRequest> = [:]
    var calls: ContextTable<ModelCallRecord> = [:]
    var traces: ContextTable<ContextTrace> = [:]
    var summaries: ContextTable<TurnSummary> = [:]
    var notes: ContextTable<ContextNote> = [:]
    var forgotten: [UUID: Bool] = [:]
    var isEmpty: Bool { details == nil && artifacts.isEmpty && chatCards.isEmpty && calls.isEmpty && notes.isEmpty && forgotten.isEmpty && summaries.isEmpty && requests.isEmpty && traces.isEmpty }
}

extension ContextRequest {
    /// Use the frozen scope for both dispatch and progress. Ordinary local
    /// replies also pin an empty preference so a later edit cannot enter.
    /// Keep explicit cloud consent and legacy requests version-bound.
    func acceptsPreferenceRevision(_ current: Int) -> Bool {
        if current == preferenceRevision { return true }
        guard let basis, basis.cloudPreferenceRevision == nil else { return false }
        return basis.isolated || !basis.target.provider.isLocal
    }
}

extension ServerState: WorkspaceRowDelta {
    var needsRowMigration: Bool {
        $installed.large || components.datasets.values.contains { $0.records.values.reduce(0, { $0 + $1.count }) > 4000 }
    }
    func workspaceSnapshot() throws -> Data {
        var snapshot = self
        try snapshot.protectWorkspaceStorage()
        for (id,row) in components.receipts where row["mail"] == .bool(true) {
            snapshot.components.receipts[id] = MailTurn.durableReceipt(row.objectValue ?? [:])
        }
        if workspaceID != nil, let split = try $installed.split() {
            snapshot.installed = nil
            snapshot.externalCatalog = split.digest
        }
        for (id,set) in components.datasets where try set.recordRow != nil {
            snapshot.components.datasets[id]?.records = [:]
            snapshot.components.datasets[id]?.externalRecords = set.revision
        }
        return try AppJSON.encoder().encode(snapshot)
    }

    func workspaceRows() throws -> [String: Data] {
        try encodedRows(excluding: nil)
    }

    func workspaceRows(excludingUnchangedIn other: any WorkspaceRowDelta) throws -> [String: Data] {
        try encodedRows(excluding: (other as? ServerState)?.context)
    }

    private func encodedRows(excluding other: ContextRows?) throws -> [String: Data] {
        var result: [String: Data] = [:]
        let encoder = AppJSON.encoder()
        encoder.outputFormatting = [.sortedKeys]
        func put<T: Encodable>(_ key: String, _ rows: [UUID: T]) throws {
            for (id, value) in rows { result[key + ":" + id.uuidString] = try encoder.encode(value) }
        }
        for (id,set) in components.datasets {
            result["dataset:" + id.uuidString] = try set.recordRow
        }
        if let workspaceID { result["catalog:" + workspaceID.uuidString] = try $installed.split()?.bytes }
        if let workspaceID { result["botInbox:" + workspaceID.uuidString] = context.sealedBotInbox }
        if let details = context.details {
            result["aboutMe:" + details.settings.workspace.uuidString] = try encoder.encode(details)
        }
        try put("artifact", artifacts)
        try put("cards", context.chatCards.mapValues { $0.filter { $0.expires == nil } }.filter { !$0.value.isEmpty })
        try put("request", context.requests.changed(from: other?.requests))
        try put("call", context.calls.changed(from: other?.calls))
        try put("note", context.notes.changed(from: other?.notes))
        try put("forgotten", context.forgotten)
        try put("summary", context.summaries.changed(from: other?.summaries))
        try put("trace", context.traces.changed(from: other?.traces))
        return result
    }

    mutating func restoreRows(_ rows: [String: Data]) throws {
        let requiresTaskHistory = try restoreWorkspaceStorage()
        try validateComponentStorage(after: nil)
        let decoder = AppJSON.decoder()
        for (key, data) in rows {
            let parts = key.split(separator: ":")
            guard parts.count == 2, let id = UUID(uuidString: String(parts[1])) else { throw StorageError("Invalid context row") }
            switch parts[0] {
            case "aboutMe":
                guard key == "aboutMe:" + id.uuidString, id == workspaceID, context.details == nil else {
                    throw StorageError("Unexpected workspace details.")
                }
                let row = try decoder.decode(WorkspaceDetails.self, from: data)
                try row.validate(workspace: workspaceID, expected: detailsGeneration)
                context.details = row
            case "botInbox":
                guard id == workspaceID, key == "botInbox:" + id.uuidString, context.sealedBotInbox == nil,
                      botInboxDigest == Data(SHA256.hash(data: data)) else {
                    throw StorageError("Mismatched bot inbox row.")
                }
                context.sealedBotInbox = data
            case "cards":
                context.chatCards[id] = (try? decoder.decode([ChatCardRecord].self, from: data))?.filter {
                    $0.expires == nil && $0.task == id
                }
            case "artifact":
                let record = try decoder.decode(ArtifactRecord.self, from: data)
                guard record.workspaceID == workspaceID, record.blobID == id,
                      key == "artifact:" + id.uuidString, artifacts[id] == nil else {
                    throw StorageError("Mismatched artifact row.")
                }
                artifacts[id] = record
            case "catalog":
                guard id == workspaceID, installed == nil, let digest = externalCatalog, digest == LocalImport.digest(data) else {
                    throw StorageError("Mismatched component catalog.")
                }
                let packages = try decoder.decode(InstalledCatalog.Value.self, from: data)
                guard packages.allSatisfy({ $0.key == $0.value.storageKey }) else {
                    throw StorageError("Invalid component installation identity.")
                }
                installed = packages
                $installed.rememberVerifiedRow(data, digest: digest)
                externalCatalog = nil
            case "dataset":
                guard var set = components.datasets[id], set.externalRecords == set.revision, set.records.isEmpty else {
                    throw StorageError("Conflicting dataset stores.")
                }
                let row = try decoder.decode(DatasetRecords.Row.self,from:data)
                guard row.id == id, row.revision == set.revision else { throw StorageError("Mismatched dataset row.") }
                set.records = row.records
                set.externalRecords = nil
                try set.validate()
                components.datasets[id] = set
            case "request":
                let request = try decoder.decode(ContextRequest.self, from: data)
                guard request.taskID == id else { throw StorageError("Mismatched context request identity.") }
                try request.validateFormat()
                for item in request.followUps ?? [] {
                    let key = FollowUpKey(device: item.deviceID, request: item.requestID)
                    guard context.followUpOwners.updateValue(id, forKey: key) == nil else {
                        throw StorageError("Duplicate follow-up identity.")
                    }
                }
                context.requests[id] = request
            case "call":
                let call = try decoder.decode(ModelCallRecord.self, from: data)
                guard call.receivedAt == nil || call.dispatchedAt != nil else {
                    throw StorageError("Invalid model call record.")
                }
                context.calls[id] = call
            case "note": context.notes[id] = try decoder.decode(ContextNote.self, from: data)
            case "forgotten": context.forgotten[id] = try decoder.decode(Bool.self, from: data)
            case "summary": context.summaries[id] = try decoder.decode(TurnSummary.self, from: data)
            case "trace": context.traces[id] = try decoder.decode(ContextTrace.self, from: data)
            default: throw StorageError("Unsupported context schema")
            }
        }
        guard detailsGeneration == context.details?.generation else { throw StorageError("Missing workspace details.") }
        guard botInboxDigest == nil || context.sealedBotInbox != nil else { throw StorageError("Missing bot inbox row.") }
        guard externalCatalog == nil else { throw StorageError("Missing component catalog.") }
        guard !components.datasets.values.contains(where: { $0.externalRecords != nil }) else { throw StorageError("Missing dataset row.") }
        try validateAccounts()
        try validateReviewCalls()
        context.taskStorage = try validateRuns()
        context.homeResearchOffsets = runs.indices.filter { context.requests[runs[$0].id]?.homeResearch != nil }
        guard !requiresTaskHistory || context.taskStorage.required || hasRetiredCopyFence(rows) else {
            throw StorageError("The protected task history is missing. The workspace was preserved.")
        }
        var consumed: [UUID: Int] = [:]
        var reservations: [UUID: Int] = [:]
        try validateSubagentCalls()
        for record in context.calls.values {
            let request = context.requests[record.taskID]
            if let request, request.selection?.executionTokenLimit != nil {
                let window = try request.executionWindow(modelID: record.modelID, purpose: record.purpose,
                                                          operationReview: record.operationReview != nil)
                let input = record.inputTokens ?? 0
                let output = record.outputTokens ?? 0
                guard record.executionTokenReservation == window, input >= 0, output >= 0,
                      input <= Int.max - output,
                      record.receivedAt != nil || (record.inputTokens == nil && record.outputTokens == nil) else {
                    throw StorageError("Missing or invalid task token reservation.")
                }
                reservations[record.taskID, default: 0] += 1
            } else if record.executionTokenReservation != nil {
                throw StorageError("Missing task token budget.")
            }
            if let digest = record.teamResultDigest {
                guard record.purpose == .lookup, record.subagent?.id != nil, record.receivedAt != nil,
                      context.requests[record.taskID]?.continuingTeam == true,
                      OperationReviewRules.validDigest(digest) else {
                    throw StorageError("Invalid delegated result receipt.")
                }
            }
            if record.purpose == .lookup && record.subagent == nil {
                consumed[record.taskID, default: 0] += 1
            }
        }
        for request in context.requests.values where request.selection?.executionTokenLimit != nil {
            guard (request.executionReservationCount ?? 0) == reservations[request.taskID, default: 0] else {
                throw StorageError("Incomplete task token ledger.")
            }
        }
        for (id, count) in consumed {
            guard let request = context.requests[id], count <= (request.lookupCount ?? 0) else {
                throw StorageError("Missing lookup authorization or inconsistent call count.")
            }
        }
    }

    func resolve(_ chat: Chat) throws -> ResolvedScope {
        let area = try chatArea(chat.areaID, projectID: chat.projectID)
        if let area { try requireArea(area) }
        guard let workspaceID else { throw StorageError("Missing workspace identity") }
        return ResolvedScope(workspaceID: workspaceID, areaID: area, projectID: chat.projectID,
                             chatID: chat.id, revision: contextRevision ?? 0)
    }

    /// Refreshing a ChatGPT catalog may discover more room. Keep the
    /// submitted budget for this attempt and its recovery. A smaller live
    /// allowance still fails the existing exact target check. All identity
    /// and credential fields come from the live catalog.
    func replyProfile(for work: Run) -> ModelProfile? {
        guard var live = app.models.first(where: { $0.id == work.modelID }) else { return nil }
        if live.kind == .chatGPT, let pin = context.requests[work.id],
           pin.basis?.method == .chatGPTSubscription, pin.connectionID == live.connectionID,
           (live.contextLength ?? 32_768) >= (pin.contextLength ?? 32_768) {
            live.contextLength = pin.contextLength
        }
        return live
    }

    func validateRequest(_ work: Run, model: ModelProfile) throws {
        try work.checkAuthority(context.requests[work.id])
        guard let request = context.requests[work.id] else {
            // Unfinished pre-pin work has no demonstrable source boundary.
            guard work.weeklySave != nil || work.status.isTerminal else {
                throw StorageError("Review the message and its sources before sending it again.")
            }
            return
        }
        if request.usesPreferredName { _ = try selectedName(request, model: model) }
        if request.projectWork != nil { _ = try Policy().current(request, in: self) }
        try requirePairedDevice(request.deviceID)
        guard let chat = app.chats.first(where: { $0.id == work.chatID && $0.archivedAt == nil }),
              request.accepts(try resolve(chat)), request.taskID == work.id,
              request.origin == work.inputMessageID, model.id == request.modelID, work.modelID == model.id,
              let origin = chat.messages.first(where: work.matches),
              request.connectionID == app.cloudConnection(for: model)?.id,
              request.credentialRevision == app.cloudConnection(for: model)?.credentialRevision,
              request.reviewModelID == app.settings.reviewModelID, request.contextLength == model.contextLength,
              request.acceptsPreferenceRevision(app.settings.preferenceRevision) else {
            throw StorageError("Context or authorization changed. Send a new message.")
        }
        if request.selection?.chatBrowse != nil {
            try validateChatBrowse(request, text: origin.text)
        }
        if request.selection?.agentTools != nil {
            try validateAgentTools(request)
        }
        try request.validateRecall(of: origin.text, state: self)
        guard let basis = request.basis else { return }
        guard basis.target == .init(model),
              let current = replyProfile(for: work),
              basis.target == .init(current), app.canUse(current, interactively: true),
              basis.method == app.cloudConnection(for: current)?.method,
              basis.reviewer == app.models.first(where: { $0.id == request.reviewModelID }).map(TaskBasis.Model.init),
              basis.originDigest == (try TaskBasis.fingerprint(origin)),
              let active = runs.first(where: { $0.id == work.id }),
              active.chatID == work.chatID, active.matches(origin), active.authority == work.authority, active.modelID == request.modelID,
              active.approvedCloud == basis.approvedCloud, active.cloudPreferenceRevision == basis.cloudPreferenceRevision,
              active.cloudCredentialRevision == request.credentialRevision else {
            throw StorageError("The task or model authorization changed. Send a new message.")
        }
        if !active.status.isTerminal,
           basis.attachmentDigest != (try pendingChatAttachments?[work.id].map { try TaskBasis.fingerprint($0) }) {
            throw StorageError("Attachments changed. Attach them to a new message.")
        }
    }
}
