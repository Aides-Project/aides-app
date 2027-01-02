import AidesCore
import Foundation
import Vapor

/// Private to the SQLite workspace snapshot. No copy of a receipt, title,
/// prompt, credential, source text or model rationale is needed for replay.
struct HomeAgentLedger: Codable, Equatable, Sendable {
    struct Entry: Codable, Equatable, Sendable {
        enum Delivery: String, Codable, Sendable { case claimed, delivered, failed }
        var read = false
        var dismissed = false
        var snoozedUntil: Date?
        var deliveredTo: UUID?
        var delivery: Delivery?
        var assessedBy: UUID?
        var suggested = false
        // Preserve legacy classifier metadata on disk without scheduling any work.
        struct LegacyCapacity: Codable, Equatable, Sendable {
            let profile: UUID
            let variant: String
            let revision: String?
            let comparison: Bool
            let tokens: Int
        }
        var firstTimeout: LegacyCapacity?
        var capacityFailure: LegacyCapacity?
        var hold: HomeTaskHold?
    }

    struct Conversation: Codable, Equatable, Sendable {
        let owner: UUID
        var value: HomeAgentConversation
        var sources: Set<String> = []
        var lastWasDraft: Bool?
        // Only the uninterrupted suffix actually seen by this local model.
        // A count from an older host cannot prove a longer active history.
        struct GeneratedTail: Codable, Equatable, Sendable {
            let modelID: UUID
            let model: String
            let count: Int
            let end: Int
        }
        var generatedTail: GeneratedTail?
        // Legacy hosts recorded at most six, without model identity.
        var generalTail: Int?
        // Up to six actual turn positions when a fit skipped a middle pair.
        // Older hosts may use only the uninterrupted suffix above.
        var generalIndices: [Int]?
        // Server-only authorization fingerprints keyed by the version shown
        // when the answer was saved. No historical source bodies are copied.
        var taskAccess: [String: String]?
        // The cursor holds no labels, text or permission to read. Separate
        // membership checks invalidate aggregate-only conclusions.
        var totals: [String: HomeAggregate]? = [:]
        var overviewScope: HomeOverviewScope?
        var overviewCursor: HomeOverviewCursor?
        // One group preceding a named drill-down. No task data or grants.
        var previousList: HomeOverviewAnchor?
        // The prior search can supply a scope for a device correction,
        // never for paging or reporting results until it is rechecked.
        var pendingOrigin: HomeOverviewAnchor?
        // A first search has no verified population yet. Its only
        // recoverable context is the user's own turn on this device.
        var pendingLookup: Int?
        // A refinement needs the original membership proof. Keep this
        // separate from a live paging cursor while a device is missing.
        var pendingSubset: HomeOverviewAnchor?
        // A known participant in a two-device request must retain its
        // identity when the missing role is completed after a restart.
        var pendingRestrictions: HomeSearchRestrictions?
    }

    /// The workspace's ISO-8601 date format omits fractional seconds. Losing a
    /// fraction on restart would reopen both rolling windows early. Keep native
    /// reference seconds for this private field and accept existing date arrays.
    @propertyWrapper
    struct ClaimTimes: Codable, Equatable, Sendable {
        var wrappedValue: [Date]

        init(wrappedValue: [Date]) { self.wrappedValue = wrappedValue }

        init(from decoder: Decoder) throws {
            let value = try decoder.singleValueContainer()
            if let times = try? value.decode([TimeInterval].self) {
                wrappedValue = times.map { Date(timeIntervalSinceReferenceDate: $0) }
            } else {
                wrappedValue = try value.decode([Date].self)
            }
        }

        func encode(to encoder: Encoder) throws {
            var value = encoder.singleValueContainer()
            try value.encode(wrappedValue.map(\.timeIntervalSinceReferenceDate))
        }
    }

    let workspace: UUID
    var settings = HomeAgentSettings()
    var devices: Set<UUID> = []
    // The version includes workspace, source, instance and visibility epoch.
    var entries: [String: Entry] = [:]
    var following: [String: Date] = [:]
    @ClaimTimes var claims: [Date] = []
    @HomeConversationStorage var conversations: [Conversation] = []
    var nextCheck: Date?

    func active(_ now: Date) -> Bool {
        settings.enabled && (settings.pausedUntil ?? .distantPast) <= now
    }

    func visibleKind(_ item: HomeCandidate, now: Date) -> Bool {
        active(now) && entries[item.version]?.dismissed != true && !settings.muted.contains(item.kind)
    }

    func visible(_ item: HomeCandidate, now: Date) -> Bool {
        guard active(now), !settings.muted.contains(item.kind) else { return false }
        let entry = entries[item.version]
        return entry?.dismissed != true && (entry?.snoozedUntil ?? .distantPast) <= now
    }

    /// A new claim must clear both limits. The earlier boundary alone
    /// cannot make an item eligible, even if a device has just reconnected.
    var nextDelivery: Date? {
        let recent = claims.sorted().suffix(3)
        guard let latest = recent.last else { return nil }
        let spacing = latest.addingTimeInterval(1800)
        guard recent.count == 3, let oldest = recent.first else { return spacing }
        return max(spacing, oldest.addingTimeInterval(86_400))
    }

    // Ordinary approvals retain their existing notification policy. Only a
    // newly advanced, linked deadline can justify an additional interruption.
    func eligible(_ item: HomeCandidate, for device: UUID, now: Date) -> Bool {
        guard devices.contains(device), visible(item, now: now), item.kind == .meeting,
              let date = item.eventDate, let previous = item.previousEventDate, date < previous,
              date > now, date.timeIntervalSince(now) <= 3600,
              (item.expiresAt ?? .distantFuture) > now,
              let entry = entries[item.version], !entry.read, entry.delivery == nil else { return false }
        if let known = item.lastReadDeadline, (item.expiresAt ?? .distantFuture) >= known { return false }
        return (nextDelivery ?? .distantPast) <= now
    }
}

extension ServerState {
    func homeCandidates(for device: UUID, now: Date, shared: [HomeCandidate]? = nil) -> [HomeCandidate] {
        guard let workspaceID, homeAgent?.settings.enabled != false,
              app.devices.contains(where: { $0.id == device }) else { return [] }
        var seen = Set<String>()
        return homeFacts(for: device, now: now, shared: shared).compactMap { source -> HomeCandidate? in
            var item = homeLinked(source, for: device, now: now)
            guard (item.expiresAt ?? .distantFuture) > now else { return nil }
            item.id = Host.digest(workspaceID.uuidString + "/" + item.id)
            item.version = Host.digest(item.id + "/" + item.version)
            guard seen.insert(item.id).inserted else { return nil }
            if let task = item.taskID, automaticEpochs?.isEmpty == false {
                item.sourceEpochs = homeSourceEpochs([task] + item.relatedTasks)
            }
            return item
        }
    }

    /// Called inside prepareWorkspaceCommit after authorization changes. The
    /// index is updated in the source transaction, even with no Home clients.
    /// Stream previews and side-table writes never trigger this path.
    mutating func reconcileHome(now: Date, force: Bool = false) {
        guard let workspaceID, context.homeWaiting != nil,
              force || context.homeRevision != app.revision else { return }
        context.homeRevision = app.revision
        if let ids = context.homePageReviews, !ids.isEmpty {
            context.homePageReviews = ids.filter { id in
                guard let row = components.receipts[id], row["status"] == .string("waiting"),
                      let stamp = row["timestamp"]?.intValue else { return false }
                return Self.homeApprovalDeadline(issuedAt: stamp) > now
            }
        }
        if homeAgent?.workspace != workspaceID { homeAgent = nil }
        if force || context.homeWriteRevision != app.revision { reconcileHomeAggregates() }
        if var stopped = homeAgent, !stopped.settings.enabled {
            // Drop revoked history while stopped. Recheck the remaining
            // grants against live sources on reactivation.
            let paired = Set(app.devices.map(\.id))
            stopped.devices.formIntersection(paired)
            let revoked = stopped.entries.filter { $0.value.hold?.retained(in: self, now: now) == false }
            for (version, entry) in revoked {
                stopped.entries[version] = nil
                if let object = entry.hold?.object { stopped.following[object] = nil }
            }
            stopped.conversations.removeAll {
                !paired.contains($0.owner) || !homeOverviewGrantsRetained($0) ||
                    $0.sources.contains(where: { revoked[$0] != nil }) ||
                    $0.value.itemVersion.map { revoked[$0] != nil } == true
            }
            stopped.nextCheck = nil
            homeAgent = stopped
            return
        }
        maintainHomeDependencies(now: now)
        guard homeAgent != nil || homeEventLinks != nil || context.homeWaiting?.isEmpty == false ||
                context.homePageReviews?.isEmpty == false || context.homeDependencyIDs?.isEmpty == false || !components.rules.isEmpty else { return }
        var ledger = homeAgent ?? HomeAgentLedger(workspace: workspaceID)
        let peers = Set(app.devices.map(\.id))
        ledger.devices.formIntersection(peers)
        ledger.claims.removeAll { now.timeIntervalSince($0) >= 86400 }
        if let until = ledger.settings.pausedUntil, until <= now {
            ledger.settings.pausedUntil = nil
            ledger.settings.version += 1
        }
        var versions = Set<String>()
        var objects = Set<String>()
        var authorized: [UUID: Set<String>] = [:]
        var wake: Date?
        func consider(_ date: Date?) {
            if let date, date > now, date < (wake ?? .distantFuture) { wake = date }
        }
        if ledger.settings.enabled {
            consider(ledger.settings.pausedUntil)
            consider(nextHomeFactCheck(after: now))
            let common = homeSharedFacts(now: now)
            for device in peers {
                for item in homeCandidates(for: device, now: now, shared: common) {
                    objects.insert(item.id)
                    authorized[device, default: []].insert(item.version)
                    guard versions.insert(item.version).inserted else { continue }
                    var entry = ledger.entries[item.version] ?? .init()
                    entry.hold = HomeTaskHold(item, in: self)
                    if let until = entry.snoozedUntil, until <= now {
                        entry.snoozedUntil = nil
                        entry.read = false
                    }
                    ledger.entries[item.version] = entry
                    consider(entry.snoozedUntil)
                    consider(item.expiresAt)
                    if let event = item.eventDate {
                        consider(event)
                        consider(event.addingTimeInterval(-3600))
                        if entry.delivery == nil && !ledger.devices.isEmpty {
                            consider(ledger.nextDelivery)
                        }
                    }
                }
            }
        }
        // Dormant versions can keep private state but never contribute a
        // candidate, permission, notification, model assessment or wakeup.
        var dormant = Set<String>()
        var held = Set<String>()
        if disabledMemory?.isEmpty == false {
            for (version, entry) in ledger.entries where !versions.contains(version) {
                guard let hold = entry.hold,
                      homeTaskPaused(hold.task) || hold.related.contains(where: homeTaskPaused),
                      hold.retained(in: self, now: now) else { continue }
                dormant.insert(version)
                held.insert(hold.object)
            }
        }
        ledger.following = ledger.following.filter { (objects.contains($0.key) || held.contains($0.key)) && $0.value > now }
        for (id, end) in ledger.following where objects.contains(id) { consider(end) }
        ledger.entries = ledger.entries.filter { versions.contains($0.key) || dormant.contains($0.key) }
        restoreHomeOverviewOffsets(in: ledger)
        var cache: [UUID: [UUID: HomeOverviewTask]] = [:]
        ledger.conversations = ledger.conversations.compactMap { stored in
            let sources = authorized[stored.owner] ?? []
            func retained(_ version: String) -> Bool { sources.contains(version) || dormant.contains(version) }
            let hidden = homeOverviewTemporarilyHidden(stored)
            guard peers.contains(stored.owner), stored.sources.allSatisfy(retained),
                  stored.value.itemVersion.map(retained) ?? true,
                  !hidden || homeOverviewGrantsRetained(stored),
                  let current = homeOverviewHistory(stored, now: now, retainingPaused: hidden,
                                                    cache: &cache[stored.owner, default: [:]]) else { return nil }
            if hidden { return stored }
            // Migrate only legacy pins that still match their exact original
            // version. Never infer a missing permission from a later status.
            guard stored.taskAccess == nil, !current.isEmpty else { return stored }
            var migrated = stored
            var access: [String: String] = [:]
            for task in current.values { access[task.reference.version] = task.authorization }
            migrated.taskAccess = access
            return migrated
        }
        ledger.nextCheck = wake
        if homeAgent != nil || !ledger.entries.isEmpty || wake != nil { homeAgent = ledger }
    }

    /// Candidates can exist before a recommendation is supported. Never
    /// allow a guessed or previously visible version to bypass that gate.
    func permitsHomeAction(_ item: HomeCandidate) -> Bool {
        guard item.kind == .dependency else { return true }
        guard let ledger = homeAgent, ledger.settings.suggestions,
              let model = HomeInference.profile(ledger.settings.modelID, in: app),
              let entry = ledger.entries[item.version] else { return false }
        return entry.assessedBy == model.id && entry.suggested
    }

    /// In-flight questions need the same live sources as the full Home
    /// surface, but must not rebuild every unrelated private transcript.
    func homeSnapshot(for device: UUID, now: Date, conversationID: UUID? = nil) throws -> HomeAgentSnapshot {
        try requirePairedDevice(device)
        guard let workspaceID else { throw Abort(.conflict) }
        var result = HomeAgentSnapshot(workspaceID: workspaceID, revision: app.revision)
        if homeAgent?.settings.enabled != false, homeAgent == nil || homeAgent?.workspace == workspaceID {
            result.scopeQueryVersion = 1
        }
        if homeAgent?.settings.enabled != false && conversationID == nil {
            result.research = researchSummaries(for: device)
            result.researchComparison = true
            if SubagentGrant.available {
                result.researchSubagentVersion = ComparisonDelivery.reviewVersion
                result.researchSeparateChecks = true
            }
        }
        guard let ledger = homeAgent, ledger.workspace == workspaceID else { return result }
        result.settings = ledger.settings
        result.settings.notifications = ledger.devices.contains(device)
        result.modelAvailable = HomeInference.profile(ledger.settings.modelID, in: app) != nil
        guard ledger.settings.enabled else { return result }
        let candidates = homeCandidates(for: device, now: now)
        let projected = candidates.filter {
            ledger.visibleKind($0, now: now) && permitsHomeAction($0)
        }.map { source in
            var item = HomeAgentItem(id: source.id, version: source.version, kind: source.kind)
            item.chatID = source.chatID
            item.taskID = source.taskID
            item.areaID = source.areaID
            item.projectID = source.projectID
            item.pageID = source.pageID
            item.receiptID = source.receiptID
            item.connectionID = source.connectionID
            item.count = source.count
            item.blockedCount = source.blockedCount
            if let task = source.taskID, context.requests[task]?.deviceID == device {
                item.queuedMessageID = source.queuedMessageID
            }
            item.interrupted = source.interrupted ? true : nil
            item.expiresAt = source.expiresAt
            if source.kind == .approval || source.kind == .meeting, let receipt = source.receiptID,
               let stamp = components.receipts[receipt]?["timestamp"]?.intValue,
               source.expiresAt == Self.homeApprovalDeadline(issuedAt: stamp) {
                item.expiresWithApproval = true
            }
            item.eventDate = source.eventDate
            item.previousEventDate = source.previousEventDate
            let entry = ledger.entries[source.version]
            item.followUntil = ledger.following[source.id]
            item.snoozedUntil = entry?.snoozedUntil
            item.sourceNames = source.sourceNames
            item.isRead = entry?.read == true
            item.eligible = ledger.eligible(source, for: device, now: now)
            item.notificationClaimedHere = entry?.deliveredTo == device &&
                (entry?.delivery == .claimed || entry?.delivery == .delivered)
            item.suggested = (source.kind == .connection || source.kind == .dependency) &&
                ledger.settings.suggestions && result.modelAvailable &&
                entry?.assessedBy == ledger.settings.modelID && entry?.suggested == true
            return item
        }.sorted { a, b in
            if (a.kind == .meeting) != (b.kind == .meeting) { return a.kind == .meeting }
            let left = min(a.eventDate ?? .distantFuture, a.expiresAt ?? .distantFuture)
            let right = min(b.eventDate ?? .distantFuture, b.expiresAt ?? .distantFuture)
            if left != right { return left < right }
            if (a.followUntil != nil) != (b.followUntil != nil) { return a.followUntil != nil }
            if a.suggested != b.suggested { return a.suggested }
            if a.blockedCount != b.blockedCount { return a.blockedCount > b.blockedCount }
            if a.count != b.count { return a.count > b.count }
            return a.id < b.id
        }
        result.items = projected.filter { ($0.snoozedUntil ?? .distantPast) <= now }
        result.snoozed = projected.filter { ($0.snoozedUntil ?? .distantPast) > now }
        let visible = Set(result.items.map(\.version))
        let visibleTasks = Set(result.items.compactMap(\.taskID))
        var cache: [UUID: HomeOverviewTask] = [:]
        var choices: HomeCorrectionDevices?
        var corrections: [UUID: HomeScopeCorrection] = [:]
        var nextTurns: [UUID: Int] = [:]
        var continuations: [HomeTaskContinuation] = []
        result.conversations = ledger.conversations.compactMap { record in
            guard record.owner == device, conversationID == nil || record.value.id == conversationID,
                  record.sources.isSubset(of: visible),
                  record.value.itemVersion.map(visible.contains) ?? true else { return nil }
            guard let current = homeOverviewHistory(record, now: now, cache: &cache),
                  current.values.allSatisfy({ $0.status != .waiting || visibleTasks.contains($0.reference.taskID) })
            else { return nil }
            let conversation = record.projecting(current)
            if let list = record.editableList,
               conversation.turns[list.cursor.search...list.cursor.page].allSatisfy({ $0.updatedTaskIDs?.isEmpty != false }) {
                if record.hasMore(list) {
                    nextTurns[record.value.id] = list.cursor.page
                }
                if let edit = homeScopeCorrection(record, list: list, caller: device, choices: &choices) {
                    corrections[record.value.id] = edit
                }
            }
            if !conversation.archived {
                // Only a current, already visible citation can be edited. A
                // historical status update is a read-only way back to the chat.
                for task in current.values where task.status == .running {
                    let ref = task.reference
                    guard conversation.turns.contains(where: {
                        $0.tasks?.contains(ref) == true && $0.updatedTaskIDs?.contains(ref.taskID) != true
                    }), let request = context.requests[ref.taskID], let attempt = request.attemptID,
                    request.followUpTarget == attempt, request.followUpModes(in: self)?.contains(.steer) != false,
                    request.basis?.selectedConnectors?.isEmpty != false, request.deviceTurn?.target == nil,
                    runs[task.offset].editInquiry == nil
                    else { continue }
                    continuations.append(.init(conversationID: conversation.id, task: ref, viewer: device,
                                               origin: request.deviceID, attemptID: attempt))
                }
            }
            return conversation
        }
        result.continuations = continuations.isEmpty ? nil : continuations
        result.scopeCorrections = corrections.isEmpty ? nil : corrections
        result.nextScopeTurns = nextTurns.isEmpty ? nil : nextTurns
        return result
    }
}
