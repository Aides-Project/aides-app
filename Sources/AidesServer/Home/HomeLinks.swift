import AidesCore
import Foundation

/// A user-selected relationship, scoped to one waiting operation. Neither the
/// event title nor the pending payload is copied into the Home store.
struct HomeEventLink: Codable, Sendable {
    let id: UUID
    let workspace: UUID
    let actor: UUID
    let receipt: UUID
    let attempt: UUID
    let digest: String
    let expires: Date
    let dataset: UUID
    let binding: UUID
    let generation: UUID
    let installationGeneration: UUID
    let epoch: UUID?
    let localOnly: Bool
    let rowKey: String
    let originalDate: Date
    var offset: Int
    var revision: Int
    var version: Int
    var timeVersion: Int?
    var projectionStamp: String?
    var date: Date
    // Only the last acknowledged action window survives a time change.
    // Older links have no baseline until an actual read can be verified.
    var lastReadDeadline: Date?

    private static func key(_ row: CJ) -> String? {
        guard let id = row["id"]?.stringValue, !id.isEmpty else { return nil }
        return LocalImport.digest(Data(id.utf8))
    }

    /// Reuse the calendar's civil-time constraints. A date without a time or
    /// an ambiguous wall clock cannot justify advancing an action deadline.
    private static func instant(_ row: CJ, in data: ComponentDataset) throws -> Date {
        guard let fields = row.objectValue,
              Set(fields.keys) == ["id", "version", "date", "time", "timeZone", "title"],
              row["title"]?.stringValue != nil,
              let day = row["date"]?.stringValue, let time = row["time"]?.stringValue,
              let zone = row["timeZone"]?.stringValue,
              let rule = try CivilTimeFields.rules(for: data.definition).first(where: {
                  $0.collection == "events" && $0.date == "date" && $0.time == "time" && $0.zone == "timeZone"
              }), let start = NoticePlan.date(day: day, time: time, zone: zone)
        else { throw RecordDatasetSearch.stale }
        try rule.validate(row)
        return Date(timeIntervalSince1970: Double(start))
    }

    init(_ source: WorkspaceSource, target: HomeEventReference, actor: UUID,
         state: ServerState, now: Date = .now) throws {
        guard state.homeAgent?.settings.enabled != false,
              source.kind == .record, source.workspace == target.workspace, let binding = source.binding,
              let generation = source.generation, let offset = source.position.split(separator: ":").last.flatMap({ Int($0) }),
              let attempt = state.context.requests[target.task]?.attemptID,
              let timestamp = state.components.receipts[target.receipt]?["timestamp"]?.intValue
        else { throw RecordDatasetSearch.stale }
        try state.validateWorkspaceSource(source)
        let row = try RecordWorkspaceAdapter.calendarEvent(source, in: state)
        let calendar = try state.homeCalendar(binding, now: now)
        let set = calendar.dataset
        guard set.id == source.id, calendar.binding.generation == generation, set.area == source.area,
              let key = Self.key(row), let version = row["version"]?.intValue, version > 0,
              let rows = set.records["events"], rows.indices.contains(offset), rows[offset] == row
        else { throw RecordDatasetSearch.stale }
        let start = try Self.instant(row, in: set)
        guard start > now else { throw RecordDatasetSearch.stale }
        id = UUID()
        workspace = source.workspace
        self.actor = actor
        receipt = target.receipt
        self.attempt = attempt
        digest = target.digest
        expires = Date(timeIntervalSince1970: Double(timestamp) + OperationLimits.approvalLifetime)
        dataset = set.id
        self.binding = binding
        self.generation = generation
        installationGeneration = calendar.installationGeneration
        epoch = state.componentEpoch(calendar.binding)
        localOnly = source.localOnly
        rowKey = key
        originalDate = start
        self.offset = offset
        revision = set.revision
        self.version = version
        timeVersion = version
        date = start
    }

    func visible(to device: UUID) -> Bool { !localOnly || actor == device }

    /// While Home is off, verify only the calendar grant and row identity.
    /// Keep the last reviewed time and revision frozen until reactivation.
    fileprivate func retainsCalendar(in state: ServerState, now: Date) -> Bool {
        guard state.workspaceID == workspace, expires > now,
              let calendar = try? state.homeCalendar(binding, now: now),
              calendar.installationGeneration == installationGeneration,
              calendar.binding.generation == generation, state.componentEpoch(calendar.binding) == epoch,
              calendar.dataset.id == dataset, calendar.dataset.revision >= revision,
              let rows = calendar.dataset.records["events"] else { return false }
        if rows.indices.contains(offset), Self.key(rows[offset]) == rowKey { return true }
        return calendar.dataset.revision > revision && rows.contains { Self.key($0) == rowKey }
    }

    /// The signed locator identifies an exact record in its original revision.
    /// Later revisions use its opaque row key only inside the same active grant.
    /// Deletion or loss of authority retires the pin in that same transaction.
    func checked(task: UUID, in state: ServerState, now: Date, committing: Bool = false) throws -> Self {
        guard state.workspaceID == workspace, state.homeAgent?.settings.enabled != false,
              expires > now, let request = state.context.requests[task], request.attemptID == attempt,
              request.scope.workspaceID == workspace, request.taskID == task,
              state.context.forgotten[request.origin] == nil, state.includesOriginal(request.origin, through: request.cutoff),
              let pending = state.components.receipts[receipt], pending["status"] == .string("waiting"),
              pending["approved"] == nil, pending["task"] == .id(task), pending["attempt"] == .id(attempt),
              pending["digest"] == .string(digest), pending["device"] == .id(request.deviceID)
        else { throw RecordDatasetSearch.stale }
        try state.requirePairedDevice(actor)
        try state.requirePairedDevice(request.deviceID)
        let calendar = try state.homeCalendar(binding, now: now)
        let set = calendar.dataset
        guard calendar.installationGeneration == installationGeneration, calendar.binding.generation == generation,
              state.componentEpoch(calendar.binding) == epoch, set.id == dataset, revision >= 0, set.revision >= revision,
              let rows = set.records["events"] else { throw RecordDatasetSearch.stale }
        // A permission change need not edit any rows. This stamp includes
        // the complete set of managers, current grants and dataset revision.
        let projection = try RecordDatasetSearch(dataset, in: state)
        if committing && projectionStamp == projection.stamp && date > now { return self }
        var current = self
        if !rows.indices.contains(offset) || Self.key(rows[offset]) != rowKey {
            // Deleting an earlier row moves the selected row. Do not retarget
            // a same-title item at the old position.
            guard set.revision > revision, let index = rows.firstIndex(where: { Self.key($0) == rowKey })
            else { throw RecordDatasetSearch.stale }
            current.offset = index
        }
        let row = rows[current.offset]
        try projection.requireLinkedCalendarRow(row, at: current.offset, manager: binding, localOnly: localOnly)
        let start = try Self.instant(row, in: set)
        // A row starts at version 1. A deletion, re-creation with the same
        // ID, then edits up to v would need at least v + 1 commits. After a
        // disabled interval, retire the link if that history is possible.
        guard start > now, version > 0, let v = row["version"]?.intValue, v >= version,
              set.revision - revision <= v, v - version <= set.revision - revision,
              (v == version && start == date) || (v > version && set.revision > revision)
        else { throw RecordDatasetSearch.stale }
        current.revision = set.revision
        current.projectionStamp = projection.stamp
        current.version = v
        if start != date {
            current.timeVersion = v
            // The outgoing version still has its authorized hold here. A
            // snapshot, a delivery or reading the unlinked approval is not
            // evidence that anyone opened this particular calendar link.
            if committing, let end = state.homeAgent?.entries.values.first(where: {
                $0.read && $0.hold?.event == id
            })?.hold?.expires {
                current.lastReadDeadline = end
            }
        }
        current.date = start
        return current
    }
}

extension ServerState {
    fileprivate func homeCalendar(_ id: UUID, now: Date) throws
        -> (binding: ComponentBinding, installationGeneration: UUID, dataset: ComponentDataset) {
        let binding = try activeBinding(id)
        guard binding.kind == .connector, binding.entry == "calendar", binding.projects.isEmpty,
              bindingInTime(id, now: now), binding.generation != nil,
              let installed = installed?[binding.component], installed.manifest.id == "calendar",
              let generation = installed.generation, let settings = components.settings[id], settings["connection"] == nil,
              settings["operations"]?.strings.contains("list") == true,
              let op = installed.definition(binding)?["operations"]?.list.first(where: { $0["id"] == .string("list") }),
              op["effects"]?.strings == ["read"], let call = op["execution"], call["adapter"] == .string("storage"),
              call["action"] == .string("list"), call["collection"] == .string("events"),
              call["slot"] == .string("calendar") else { throw RecordDatasetSearch.stale }
        let grant = try storageAccess(binding, execution: call)
        let set = grant.dataset
        guard set.definition["id"] == .string("calendar"), set.manager == installed.installation,
              set.copiesVerified != false, !LocalDatasetUse.sensitive(set, in: self),
              grant.projection?.isSuperset(of: ["id", "version", "title", "time", "date", "timeZone"]) != false
        else { throw RecordDatasetSearch.stale }
        return (binding, generation, set)
    }

    mutating func pruneHomeEventLinks() {
        guard let links = homeEventLinks else { return }
        let now = Date.now
        let enabled = homeAgent?.settings.enabled != false
        for (task, link) in links {
            if !enabled || homeTaskPaused(task) {
                // Check only the task's revocation metadata. In particular,
                // componentReview would resolve the user's original input.
                guard homeReviewRetained(task: task, receipt: link.receipt, now: now),
                      (try? requirePairedDevice(link.actor)) != nil,
                      enabled || link.retainsCalendar(in: self, now: now) else {
                    homeEventLinks?[task] = nil
                    continue
                }
                if !enabled { continue }
            } else {
                guard let offset = homeRunOffset(task),
                      homeTask(runs[offset], for: link.actor, now: now)?.receiptID == link.receipt else {
                    homeEventLinks?[task] = nil
                    continue
                }
            }
            // Calendar access is independently authorized by workspace search.
            // A paused task cannot display the link, but losing the calendar
            // grant or deleting its row must permanently retire it now.
            let current = try? link.checked(task: task, in: self, now: now, committing: true)
            homeEventLinks?[task] = current
        }
        if homeEventLinks?.isEmpty == true { homeEventLinks = nil }
    }

    /// Only enrich an existing authorized, actionable projection. Home cannot
    /// create or approve an operation, or turn a one-turn citation into a link.
    func homeLinked(_ candidate: HomeCandidate, for device: UUID, now: Date) -> HomeCandidate {
        guard candidate.kind == .approval, let task = candidate.taskID, let link = homeEventLinks?[task],
              candidate.receiptID == link.receipt, link.visible(to: device),
              (try? requirePairedDevice(device)) != nil,
              let current = try? link.checked(task: task, in: self, now: now),
              current.date < current.originalDate,
              let version = try? TaskBasis.fingerprint([candidate.version, current.id.uuidString, String(current.timeVersion ?? current.version)])
        else { return candidate }
        var item = candidate
        item.kind = .meeting
        item.version = version
        item.eventDate = current.date
        item.previousEventDate = current.originalDate
        item.lastReadDeadline = current.lastReadDeadline
        let grantExpiry = components.settings[current.binding]?["expires"]?.intValue.map {
            Date(timeIntervalSince1970: Double($0))
        }
        item.expiresAt = min(current.date, candidate.expiresAt ?? current.expires, grantExpiry ?? current.expires)
        return item
    }
}

extension ServerState {
    /// A record search normally spans all personal datasets. Narrow its
    /// input before the query runs, then validate each resulting signature
    /// against the full live workspace before returning a title.
    func homeCalendarSearchScope() -> Self {
        let now = Date.now
        var scope = self
        scope.components.datasets = [:]
        guard homeAgent?.settings.enabled != false else { return scope }
        for binding in bindings ?? [] where binding.kind == .connector && binding.entry == "calendar" {
            if let active = try? homeCalendar(binding.id, now: now) {
                scope.components.datasets[active.dataset.id] = active.dataset
            }
        }
        return scope
    }

    /// Called only when the user opens the original operation review.
    func homeEventReference(_ run: Run, sequence: Int?, for device: UUID) -> HomeEventReference? {
        let now = Date.now
        guard let workspaceID, homeAgent?.settings.enabled != false, !homeTaskPaused(run.id), let sequence,
              bindings?.contains(where: {
                  $0.entry == "calendar" && (try? homeCalendar($0.id, now: now)) != nil
              }) == true,
              let action = homeTask(run, for: device, now: now), action.kind == .approval,
              let receipt = action.receiptID, let digest = components.receipts[receipt]?["digest"]?.stringValue
        else { return nil }
        let active: HomeEventLink?
        if let link = homeEventLinks?[run.id] {
            guard link.visible(to: device), link.receipt == receipt,
                  let current = try? link.checked(task: run.id, in: self, now: now) else { return nil }
            active = current
        } else { active = nil }
        return HomeEventReference(workspace: workspaceID, task: run.id, receipt: receipt, digest: digest,
                                  sequence: sequence, linked: active?.id, eventVersion: active?.version, startsAt: active?.date)
    }
}
