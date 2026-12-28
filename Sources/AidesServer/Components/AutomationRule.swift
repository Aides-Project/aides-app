import AidesCore
import Foundation
import Vapor

/// A rule has its own origin. Neither a Chat nor a user Message is synthesized.
/// Inputs are immutable and store only explicit configuration, never event payloads.
struct AutomationRule: Codable, Sendable {
    enum Trigger: String, Codable { case manual, schedule, data, external, record }
    enum Status: String, Codable { case ready, queued, running, completed, failed, interrupted, paused, exhausted, revoked }
    struct Event: Codable, Sendable {
        let id: UUID
        let key: String
        let accepted: Int
        // Absent for scheduler-generated events and pre-upgrade records.
        var requestedBy: UUID?
        // Optional on existing rules. An accepted event can be cancelled before
        // dispatch, so queue time must never stand in for an actual run.
        var started: Int?
        var outcome: Status?
    }

    let id: UUID
    let workspace: UUID
    // Immutable grant origin and audience of private or pre-upgrade results.
    let device: UUID
    let executor: UUID?
    let recipient: UUID?
    var approvedBy: UUID?
    var editedBy: UUID?
    var executionDevice: UUID { executor ?? device }
    var notificationDevice: UUID { recipient ?? device }
    let binding: UUID
    private(set) var bindingVersion: Int
    let area: UUID
    let name: String
    let operation: String
    let trigger: Trigger
    let input: CJ
    let timeZone: String
    let schedule: String?
    let weekday: Int?
    let budget: Int
    let model: UUID?
    private(set) var lock: String
    // Private comparison inputs for one explicit reauthorization after
    // migration. No data, resource handle, account secret or grant is copied.
    struct PreviousSelection: Codable, Sendable {
        let generation: UUID?
        let operations: [String]
    }
    var previousSelection: PreviousSelection?
    // Persist even after the old source comparison is consumed. Unversioned
    // producer requests may have been deferred since before the migration.
    var requiresEventVersion: Bool?
    let dataset: UUID?
    var network: Bool?
    var etag: String?
    var lastRefresh: Int?
    var retryAfter: Int?
    var failures: Int?
    var syncIssue: SyncIssue?
    var resumes: Int?
    var notification: NoticePlan?
    var dataRevision: Int?
    var next: Int?
    var version = 1
    var enabled = true
    var spent = 0
    var events = [Event]()
    var pending = [Event]()
    var current: UUID?
    var status = Status.ready
    var result: CJ?
    var workspaceResultPin: String?
    // Server-only, pinned at the first queued event. Never renew the deadline
    // while retaining a checkpoint, even if the next refresh succeeds.
    var purposeGrant: DataPurposeGrant?
    var call: UUID?
    var modelCalls = 0
    var tokens = 0

    init(_ payload: CJ, device: UUID, state: ServerState, now: Date) throws {
        id = UUID()
        guard let workspace = state.workspaceID else { throw Abort(.conflict) }
        self.workspace = workspace
        self.device = device
        executor = state.devices?.host
        approvedBy = device
        editedBy = device
        guard payload["expectedHost"] == nil || payload["expectedHost"] == executor.map(CJ.id),
              payload["executor"] == nil, payload["device"] == nil, payload["creator"] == nil,
              payload["approvedBy"] == nil, payload["recipient"] == nil else {
            throw Abort(.conflict)
        }
        binding = try payload.identifier("binding")
        let granted = try state.activeBinding(binding)
        area = granted.area
        bindingVersion = granted.version
        name = try AidesService.required(payload.field("name"), max: 80)
        operation = try payload.field("operation")
        guard let trigger = Trigger(rawValue: try payload.field("trigger")),
              let timeZone = payload["timeZone"]?.stringValue, TimeZone(identifier: timeZone) != nil,
              let budget = payload["budget"]?.intValue, (1...100).contains(budget),
              payload["model"] == nil || payload["model"]?.uuid != nil,
              let input = payload["input"], input.objectValue != nil, try JSONEncoder().encode(input).count <= 16_384
        else { throw Abort(.badRequest) }
        self.input = input
        self.trigger = trigger
        self.timeZone = timeZone
        self.budget = budget
        model = payload["model"]?.uuid
        dataset = state.components.settings[binding]?["dataset"]?.uuid
        if let dataset { dataRevision = state.components.datasets[dataset]?.revision }
        if trigger == .data && dataRevision == nil { throw Abort(.badRequest) }
        schedule = payload["schedule"]?.stringValue
        weekday = payload["weekday"]?.intValue
        if trigger == .schedule {
            guard let schedule, schedule.wholeMatch(of: /([01][0-9]|2[0-3]):[0-5][0-9]/) != nil,
                  payload["weekday"] == nil || (1...7).contains(weekday ?? 0) else { throw Abort(.badRequest) }
            next = try Self.nextTime(schedule, zone: timeZone, weekday: weekday, after: now)
        }
        if let descriptor = state.installed?[granted.component]?.definition(granted)?["operations"]?.list.first(where: {$0["id"] == payload["operation"]}),
           descriptor["execution"]?["refresh"] == .bool(true) || HostCapability.isSync(descriptor["execution"]) {
            guard payload["network"] == .bool(true), trigger == .schedule, model == nil,
                  descriptor["execution"]?["method"]?.text == "GET" || HostCapability.isSync(descriptor["execution"]) else { throw Abort(.forbidden) }
            network = true
        }
        if trigger == .record {
            guard model == nil, input == .object([:]), let target = payload["target"]?.uuid else { throw Abort(.forbidden) }
            recipient = target
            notification = try NoticePlan(payload,grant:granted,state:state,now:now)
            next = Int(now.timeIntervalSince1970)
        } else {
            guard payload["target"] == nil else { throw Abort(.badRequest) }
            recipient = nil
        }
        lock = try state.automationLock(binding: granted, operation: operation, input: input, device: device, model: model,
                                        executor: executor, recipient: recipient)
    }

    /// Strict matching skips nonexistent local times. Use the first occurrence on a
    /// fall-back day, then exclude that local date when computing the next slot.
    static func nextTime(_ schedule: String, zone: String, weekday: Int?, after: Date) throws -> Int {
        guard let timeZone = TimeZone(identifier: zone),
              let date = ScheduleWallTime.next(schedule, weekday: weekday, zone: timeZone, after: after)
        else { throw Abort(.badRequest) }
        return Int(date.timeIntervalSince1970)
    }

    @discardableResult
    func validate(_ state: ServerState, now: Date = .now) throws -> AutomationAuthority {
        let grant = try state.activeBinding(binding)
        if let approvedBy { try state.requirePairedDevice(approvedBy) }
        if let current, let actor = events.first(where: { $0.id == current })?.requestedBy {
            try state.requirePairedDevice(actor)
        }
        guard enabled, workspace == state.workspaceID, bindingVersion == grant.version, grant.area == area,
              (trigger == .record) == (notification != nil) else { throw Abort(.forbidden) }
        let auth = try state.automationAuthority(binding: grant, operation: operation, input: input, device: device,
                                                 model: model, executor: executor, recipient: recipient)
        guard lock == auth.lock else { throw Abort(.forbidden) }
        let retained = current != nil || !pending.isEmpty || result != nil || state.components.sync?[id] != nil
        try auth.check(purposeGrant, retained: retained, now: now)
        return auth
    }

    func checkEdit(_ payload: CJ) throws {
        guard payload["ruleVersion"] == nil || payload["ruleVersion"] == .int(version),
              payload["workspaceID"] == nil || payload["workspaceID"] == .id(workspace),
              payload["target"] == nil, payload["executor"] == nil, payload["device"] == nil,
              payload["recipient"] == nil, payload["approvedBy"] == nil, payload["creator"] == nil
        else { throw Abort(.conflict) }
    }

    @discardableResult
    mutating func enqueue(key: String, now: Int, requestedBy: UUID? = nil) throws -> Bool {
        if events.contains(where: { $0.key == key }) { return false }
        guard enabled, spent + pending.count < budget, events.count < 100, pending.count < 16 else {
            throw Abort(.tooManyRequests)
        }
        let event = Event(id: UUID(), key: key, accepted: now, requestedBy: requestedBy)
        events.append(event)
        pending.append(event)
        if current == nil { status = .queued }
        return true
    }

    // The remaining temporary gate belongs to the account. Migrated rules
    // have their own persisted disabled state, even after a feature is restored.
    func suspended(in state: ServerState) -> Bool {
        !state.connectionEnabled(for: binding)
    }

    /// End one authorization interval. Preserve budget, evidence of external
    /// calls, backoff and every accepted event key, including unstarted ones.
    mutating func stop(at now: Date) throws {
        if enabled {
            guard version < Int.max else { throw Abort(.conflict) }
            version += 1
        }
        enabled = false
        if status != .revoked && status != .interrupted { status = .paused }
        current = nil
        pending.removeAll()
        next = nil
        purposeGrant = nil
        let uncertain = syncIssue == .unknown
        clearSync()
        if uncertain { syncIssue = .unknown }
        // A reset must not offer a notification already claimed on a peer,
        // even if its clock was ahead or the reset fell in the same second.
        if let plan = notification {
            let latest = max(plan.items.map(\.due).max() ?? 0, Int(now.timeIntervalSince1970))
            guard latest < Int.max else { throw Abort(.conflict) }
            notification?.reset(at: now)
            notification?.since = max(plan.since, latest + 1)
        }
    }

    /// Verify today's grant and, independently, compare it to the old lock.
    /// Ignore only the rotated binding version/generation and a narrowing of
    /// the operation list. Never transfer a schedule to another account,
    /// dataset, execution definition, resource, host, model or recipient.
    func restoredSource(in state: ServerState) throws -> ComponentBinding {
        guard !enabled, status != .revoked, let previousSelection, workspace == state.workspaceID,
              let index = state.bindings?.firstIndex(where: { $0.id == binding }),
              var fields = state.components.settings[binding]?.objectValue,
              let selected = fields["operations"]?.strings, selected.contains(operation),
              Set(selected).isSubset(of: previousSelection.operations)
        else { throw Abort(.forbidden) }
        let active = try state.activeBinding(binding)
        guard active.area == area, active.version > bindingVersion else { throw Abort(.forbidden) }
        var comparison = state
        var original = active
        original.version = bindingVersion
        original.generation = previousSelection.generation
        comparison.bindings?[index] = original
        fields["operations"] = .array(previousSelection.operations.map(CJ.string))
        comparison.components.settings[binding] = .object(fields)
        guard try comparison.automationLock(binding: original, operation: operation, input: input,
            device: device, model: model, executor: executor, recipient: recipient) == lock else {
            throw Abort(.forbidden)
        }
        return active
    }

    mutating func reauthorize(in state: ServerState, by actor: UUID, now: Date) throws {
        if previousSelection != nil, try state.activeBinding(binding).version != bindingVersion {
            let active = try restoredSource(in: state)
            bindingVersion = active.version
            lock = try state.automationLock(binding: active, operation: operation, input: input,
                device: device, model: model, executor: executor, recipient: recipient)
        }
        previousSelection = nil
        enabled = true
        approvedBy = actor
        try state.preventDuplicatePlan(self)
        try validate(state, now: now)
    }

    func due(in state: ServerState, now: Int) -> Bool {
        guard enabled, !suspended(in: state), current == nil, spent < budget else { return false }
        if trigger == .record || syncInFlight(in: state) { return false }
        if let retryAfter, now < retryAfter { return false }
        if let throttle = syncThrottle(in: state), now < throttle { return false }
        if !pending.isEmpty { return true }
        if trigger == .schedule, let next, next <= now { return true }
        if trigger == .data, let dataset { return dataRevision != state.components.datasets[dataset]?.revision }
        return false
    }

    mutating func claim(in state: ServerState, at date: Date) throws -> UUID? {
        let now = Int(date.timeIntervalSince1970)
        guard due(in: state, now: now) else { return nil }
        let auth = try validate(state, now: date)
        if !pending.isEmpty, let next, next <= now, let schedule, isSync(in: state) {
            // One already queued read covers a coincident retry or calendar slot.
            self.next = try Self.nextTime(schedule, zone: timeZone, weekday: weekday, after: date)
        }
        if pending.isEmpty, let next, next <= now, let schedule {
            self.next = try Self.nextTime(schedule, zone: timeZone, weekday: weekday, after: date)
            // Past read-only slots collapse to one refresh. Never catch up a model invocation.
            if model != nil && now - next >= 60 { return nil }
            try enqueue(key: "schedule-\(next)", now: now)
        }
        if pending.isEmpty, trigger == .data {
            guard let dataset, let revision = state.components.datasets[dataset]?.revision else { throw Abort(.forbidden) }
            dataRevision = revision
            try enqueue(key: "data-\(revision)", now: now)
        }
        guard !pending.isEmpty else { return nil }
        if purposeGrant == nil { purposeGrant = auth.grant }
        let event = pending.removeFirst()
        if let actor = event.requestedBy { try state.requirePairedDevice(actor) }
        if let index = events.firstIndex(where: { $0.id == event.id }) {
            events[index].started = now
        }
        spent += 1
        status = .running
        current = event.id
        call = nil
        if network != true { result = nil; workspaceResultPin = nil }
        syncIssue = nil
        return event.id
    }
}

extension ServerState {
    func automationLock(binding: ComponentBinding, operation: String, input: CJ, device: UUID, model: UUID?,
                        executor: UUID?, recipient: UUID?) throws -> String {
        try automationAuthority(binding: binding, operation: operation, input: input, device: device,
                                model: model, executor: executor, recipient: recipient).lock
    }

    fileprivate func automationAuthority(binding: ComponentBinding, operation: String, input: CJ, device: UUID,
                                         model: UUID?, executor: UUID?, recipient: UUID?) throws -> AutomationAuthority {
        try requirePairedDevice(device)
        guard !LocalDatasetUse.applies(binding, in: self),
              binding.kind == .connector, binding.projects.isEmpty, binding.enabled,
              let package = installed?[binding.component], let generation = package.executionGeneration ?? package.generation,
              let settings = components.settings[binding.id], settings["operations"]?.strings.contains(operation) == true,
              let op = package.definition(binding)?["operations"]?.list.first(where: { $0["id"]?.text == operation }),
              op["availability"]?.strings.contains("automation") == true,
              OperationEligibility.permits(op,"automation"),
              (op["execution"]?["refresh"] != .bool(true) && !HostCapability.isSync(op["execution"])) || model == nil, let schema = op["input"] else { throw Abort(.forbidden) }
        try ComponentSchema.check(input, schema)
        var pins = [try TaskBasis.fingerprint(binding), try TaskBasis.fingerprint(settings), generation.uuidString,
                    try TaskBasis.fingerprint(ActivationChoice.reviewedOperation(op)),
                    try TaskBasis.fingerprint(input), device.uuidString]
        // Old grants had no routing pins. Keep their original fingerprint
        // and invocation identity instead of migrating them to a new device.
        if let executor {
            try requirePairedDevice(executor)
            guard devices?.host == executor,
                  devices?.profiles.contains(where: { $0.id == executor && $0.verifiedHost == true }) == true
            else { throw Abort(.forbidden) }
            pins.append("executor-" + executor.uuidString)
        }
        if let recipient {
            try requirePairedDevice(recipient)
            pins.append("recipient-" + recipient.uuidString)
        }
        if let execution = op["execution"], execution["adapter"] == .string("storage"),
           execution["action"] != .string("documents") {
            guard try grantedDataset(binding, execution: execution).copiesVerified != false else { throw Abort(.forbidden) }
        }
        if let account = settings["connection"]?.uuid {
            guard let connection = components.connections[account], let definition = package.definition(binding),
                  connection["installation"]?.text == binding.component, connection["entry"]?.text == binding.entry
            else { throw Abort(.forbidden) }
            try checkConnection(connection,id:account,operation:op,definition:definition)
            pins.append(try TaskBasis.fingerprint(connection))
        } else if op["connection"] != nil { throw Abort(.forbidden) }
        if let model {
            let account = settings["connection"]?.uuid.flatMap { components.connections[$0] }
            guard let execution = op["execution"], !ContentUse.isolated(execution,account:account),
                  let selected = app.models.first(where: { $0.id == model }),
                  app.canUse(selected, interactively: false), selected.kind == .mlx || selected.kind == .mock else {
                throw Abort(.forbidden, reason: "Choose an available local model for background summaries.")
            }
            pins.append(try TaskBasis.fingerprint(TaskBasis.Model(selected)))
        }
        var selector: String?
        if let execution = op["execution"], DataPurposePolicy.managed(execution),
           op["resources"]?.arrayValue?.isEmpty == false {
            // Match the host's single-resource choice before pinning the rule.
            let resources = AppleSourceGrant.ordinaryResources(settings)
            selector = input["resource"] == nil && resources.count == 1 ? resources.first : input["resource"]?.stringValue
            guard let selector, resources.contains(where: { $0.utf8.elementsEqual(selector.utf8) }) else { throw ComponentAdapterError.denied }
        }
        var selection: Set<DataPurpose> = [.storage, .automation, .display, .index, .vector]
        if model != nil { selection.insert(.localModel) }
        let live = try DataPurposePolicy.grant(for: op, binding: binding, state: self, resource: selector)?
            .restricted(to: selection)
        pins += try AutomationAuthority.pins(live, summarizing: model != nil)
        return try AutomationAuthority(lock: TaskBasis.fingerprint(pins), grant: live)
    }

    func automation(_ raw: CJ) throws -> AutomationRule {
        try JSONDecoder().decode(AutomationRule.self, from: JSONEncoder().encode(raw))
    }

    func automationProjection(_ raw: CJ, device: UUID? = nil) -> CJ? {
        guard let rule = try? automation(raw) else { return nil }
        var result = (raw.objectValue ?? [:]).filter { key, _ in
            ["id","name","binding","trigger","schedule","weekday","timeZone","operation","status","enabled",
             "budget","spent","bindingVersion","model","modelCalls","tokens","lastRefresh","retryAfter","network"].contains(key)
        }
        if !rule.enabled, rule.previousSelection != nil, components.rules[rule.id] == raw,
           let active = try? rule.restoredSource(in: self) {
            // Let clients offer Resume only against the verified current source.
            // This projection changes neither the saved rule nor its authority.
            result["bindingVersion"] = .int(active.version)
        }
        result["configuredEnabled"] = .bool(rule.enabled)
        result["version"] = .int(rule.version)
        result["creator"] = .id(rule.device)
        result["approvedBy"] = .id(rule.approvedBy ?? rule.device)
        result["editedBy"] = rule.editedBy.map(CJ.id)
        result["executor"] = rule.executor.map(CJ.id)
        if rule.trigger == .record {
            result["target"] = .id(rule.notificationDevice)
            result["preview"] = rule.notification.map { .bool($0.preview) }
        }
        if rule.enabled && rule.suspended(in: self) {
            result["enabled"] = .bool(false)
            result["status"] = .string("paused")
        } else if rule.enabled {
            do {
                try rule.validate(self)
                if components.rules[rule.id] == raw, let device,
                   (try? Policy().page(device, in: self).workspace) == rule.workspace {
                    result["result"] = rule.visibleResult(in: self, to: device)
                    // The record scheduler's next check isn't a reminder date.
                    // Individual record dates, event keys and payloads stay private.
                    if rule.trigger == .schedule, rule.spent + rule.pending.count < rule.budget,
                       let next = rule.next {
                        result["nextTrigger"] = .int(max(next, rule.retryAfter ?? 0, rule.syncThrottle(in: self) ?? 0))
                    }
                    if rule.trigger != .record {
                        let queued = Set(rule.pending.map(\.id))
                        result["recentRuns"] = .array(rule.events.reversed().compactMap { event -> CJ? in
                            guard let started = event.started, !queued.contains(event.id) else { return nil }
                            let status = event.outcome ?? (event.id == rule.current ? .running : .interrupted)
                            return .object(["started": .int(started), "status": .string(status.rawValue)])
                        })
                    }
                }
                if rule.network == true { result["stale"] = .bool(rule.syncStale) }
                if rule.isSync(in: self) {
                    result["issue"] = rule.syncIssue.map { .string($0.label) }
                    if let until = rule.syncThrottle(in: self), until > Int(Date.now.timeIntervalSince1970) {
                        result["issue"] = .string("throttled")
                        result["retryAfter"] = .int(max(rule.retryAfter ?? 0, until))
                    }
                    if let draft = try? components.checkpoint(rule.id)?.draft {
                        result["pages"] = .int(draft.pages)
                        result["rebuilding"] = .bool(draft.rebuilding)
                    }
                }
                if let plan = rule.notification {
                    result["delivery"] = .string(plan.summary)
                    result["permission"] = plan.permission.map(CJ.string)
                    // Show the receiving device when a rolling schedule needs
                    // attention without exposing a title, date or record key.
                    if device == rule.notificationDevice, rule.spent < rule.budget,
                       let revision = plan.revision, plan.next == nil,
                       try grantedDataset(activeBinding(rule.binding),execution:plan.execution).revision == revision {
                        result["noUpcomingRecords"] = .bool(true)
                    }
                }
            }
            catch {
                result["status"] = .string("revoked")
                result["enabled"] = .bool(false)
                result["configuredEnabled"] = .bool(false)
            }
        }
        return .object(result)
    }

    /// The caller owns the migration transaction and the one revision bump.
    /// A whole-Area pause covers rules even if their source has disappeared.
    /// A member pause excludes known siblings. Orphans in this Area have no
    /// verifiable unaffected source and must never re-enter recovery.
    mutating func disablePausedRules(in area: UUID, installations: Set<String>?, now: Date) throws {
        guard installations?.isEmpty != true else { return }
        for (id, raw) in components.rules where raw["area"]?.uuid == area {
            let source = bindings?.first { $0.id == raw["binding"]?.uuid && $0.area == area }
            if let installations, let source, !installations.contains(source.component) { continue }
            var rule = try automation(raw)
            guard rule.id == id else { throw Abort(.conflict) }
            if let source, source.enabled, source.version == rule.bindingVersion, rule.status != .revoked,
               let operations = components.settings[source.id]?["operations"]?.strings,
               operations.contains(rule.operation), rule.previousSelection == nil {
                rule.previousSelection = .init(generation: source.generation, operations: operations)
            }
            if let call = rule.call, var receipt = components.receipts[call]?.objectValue,
               receipt["source"] == .string("automationSummary"), receipt["rule"] == .id(id),
               receipt["status"] == .string("dispatching") {
                // Summary calls have no binding on their receipt, so the
                // normal binding retirement pass cannot identify them.
                receipt["status"] = .string("unknown")
                components.receipts[call] = .object(receipt)
            }
            try rule.stop(at: now)
            rule.requiresEventVersion = true
            components.sync?[id] = nil
            components.rules[id] = try .encoding(rule)
        }
    }

    mutating func editAutomation(_ payload: CJ, device: UUID, now: Date = .now) throws {
        try requirePairedDevice(device)
        guard payload["workspaceID"] == nil || payload["workspaceID"] == workspaceID.map(CJ.id) else { throw Abort(.conflict) }
        if let revision = payload["scheduleZoneRevision"] {
            guard payload["action"]?.text == "automate", payload["trigger"]?.text == "schedule",
                  payload["workspaceID"] == workspaceID.map(CJ.id),
                  let setting = context.details?.settings.scheduleTimeZone, let zone = setting.value,
                  revision == .int(setting.revision), payload["timeZone"]?.text == zone else {
                throw Abort(.conflict, reason: "The default time zone changed. Review this schedule.")
            }
        }
        if payload["action"]?.text == "automate" {
            guard components.rules.count < 128 else { throw Abort(.tooManyRequests) }
            let rule = try AutomationRule(payload, device: device, state: self, now: now)
            try preventDuplicatePlan(rule)
            components.rules[rule.id] = try .encoding(rule)
            return
        }
        let id = try payload.identifier("rule")
        guard let raw = components.rules[id] else { throw Abort(.notFound) }
        var rule = try automation(raw)
        try rule.checkEdit(payload)
        if payload["action"]?.text == "removeRule" {
            components.sync?[id] = nil
            components.rules[id] = nil
            return
        }
        guard payload["action"]?.text == "pauseRule", let enabled = payload["enabled"]?.boolValue else { throw Abort(.badRequest) }
        guard enabled != rule.enabled, rule.status != .revoked else { throw Abort(.conflict) }
        if enabled {
            guard rule.spent < rule.budget, rule.version < Int.max else { throw Abort(.forbidden) }
            try rule.stop(at: now)
            try rule.reauthorize(in: self, by: device, now: now)
            if rule.trigger == .schedule, let schedule = rule.schedule {
                rule.next = try AutomationRule.nextTime(schedule, zone: rule.timeZone, weekday: rule.weekday, after: now)
            }
            if let dataset = rule.dataset {
                guard let revision = components.datasets[dataset]?.revision else { throw Abort(.forbidden) }
                rule.dataRevision = revision
            }
            rule.status = .ready
            rule.version += 1
        } else {
            try rule.stop(at: now)
        }
        rule.editedBy = device
        components.sync?[id] = nil
        components.rules[id] = try .encoding(rule)
    }
}

extension ServerState {
    func networkCache(for binding:ComponentBinding, operation:String, input:CJ, device:UUID, now: Date = .now) -> CJ? {
        guard let active = try? activeBinding(binding.id), active.generation == binding.generation,
              active.version == binding.version, active.area == binding.area, active.component == binding.component,
              active.entry == binding.entry, active.kind == binding.kind else { return nil }
        var latest: (time: Int, id: String, data: CJ)?
        for (key, raw) in components.rules where raw["network"] == .bool(true) && raw["binding"]?.uuid == binding.id {
            guard let rule = try? automation(raw), rule.id == key, rule.input == input, rule.operation == operation,
                  !rule.isSync(in: self), let time = rule.lastRefresh, time > 0,
                  (time, key.uuidString) > (latest?.time ?? 0, latest?.id ?? ""),
                  var data = rule.visibleResult(in: self, to: device)?.objectValue else { continue }
            data["fetchedAt"] = .string(Date(timeIntervalSince1970:Double(time)).ISO8601Format())
            data["cacheState"] = .string(rule.stale(at: now) ? "stale" : "cached")
            latest = (time, key.uuidString, .object(data))
        }
        return latest?.data
    }
}
