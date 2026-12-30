import AidesCore
import Foundation

/// A signed source selects the existing event. The component may propose a
/// change, but only the exact value independently derived here can be approved.
struct CalendarHandoff: Sendable {
    let original: CJ
    let schedule: CJ
    let commit: CJ

    init(departure: TravelEvent, revision: Int) {
        original = .null
        schedule = departure.record
        commit = .object(["revision": .int(revision), "records": .array([departure.record])])
    }

    init(event: CJ, revision: Int, minutes: Int) throws {
        guard var row = event.objectValue, Set(row.keys) == ["id","version","title","date","time","timeZone"],
              let id = event["id"]?.stringValue, !id.isEmpty,
              let version = event["version"]?.intValue, version >= 0, version < Int.max,
              let title = event["title"]?.stringValue, !title.isEmpty,
              let day = event["date"]?.stringValue, let time = event["time"]?.stringValue,
              let region = event["timeZone"]?.stringValue, let zone = TimeZone(identifier: region),
              revision >= 0, revision < Int.max, minutes != 0, (-720...720).contains(minutes),
              let timestamp = NoticePlan.date(day: day, time: time, zone: region)
        else { throw ComponentAdapterError.invalid }

        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let before = Date(timeIntervalSince1970: Double(timestamp))
        let after = before.addingTimeInterval(TimeInterval(minutes * 60))
        // A clock transition makes elapsed time and the requested wall-clock
        // change disagree. Require an explicit new request instead of guessing.
        guard zone.secondsFromGMT(for: before) == zone.secondsFromGMT(for: after) else {
            throw ComponentAdapterError.conflict
        }
        func civil(_ date: Date) throws -> (String, String) {
            let parts = calendar.dateComponents([.year,.month,.day,.hour,.minute,.second], from: date)
            guard let y = parts.year, (1...9999).contains(y), let m = parts.month, let d = parts.day,
                  let h = parts.hour, let minute = parts.minute else { throw ComponentAdapterError.invalid }
            let start = date.addingTimeInterval(-86400)
            guard calendar.nextDate(after: start, matching: parts, matchingPolicy: .strict, repeatedTimePolicy: .first) == date,
                  calendar.nextDate(after: start, matching: parts, matchingPolicy: .strict, repeatedTimePolicy: .last) == date
            else { throw ComponentAdapterError.conflict }
            return (String(format: "%04d-%02d-%02d", y, m, d), String(format: "%02d:%02d", h, minute))
        }
        guard try civil(before) == (day, time) else { throw ComponentAdapterError.invalid }
        let (date, clock) = try civil(after)
        row["date"] = .string(date)
        row["time"] = .string(clock)
        original = event
        schedule = .object(row)
        commit = .object(["revision": .int(revision), "records": .array([.object(row)])])
    }

    var lookup: CJ {
        .object(["ids": .array([original["id"] ?? .null]), "fields": .array([.string("id"), .string("version")]), "limit": .int(1)])
    }

    func check(operation: String, input: CJ) throws {
        // Swift string equality alone accepts normalization changes. Require
        // the component to preserve the actual bytes of identifiers and title.
        let expected: CJ
        switch operation {
        case "schedule" where original != .null: expected = schedule
        case "commit": expected = commit
        case "list" where original != .null: expected = lookup
        default: throw ComponentAdapterError.denied
        }
        guard input == expected, try JSONEncoder.sortedComponent(input) == JSONEncoder.sortedComponent(expected)
        else { throw ComponentAdapterError.denied }
    }

    var preview: String {
        let start = [original["date"], original["time"]].compactMap { $0?.stringValue }.joined(separator: " ")
        let end = [schedule["date"], schedule["time"], schedule["timeZone"]].compactMap { $0?.stringValue }.joined(separator: " ")
        if original == .null { return "＋ Travel\n" + end }
        return start + " → " + end
    }
}

extension CalendarHandoff {
    init(_ record: AreaHandoffRecord, binding: ComponentBinding, request: ContextRequest, in state: ServerState) throws {
        let source = record.proposal.source
        guard record.proposal.action.calendar,
              source.binding == binding.id, let generation = source.generation, binding.generation == generation,
              binding.area == record.targetAreaID, binding.entry == "calendar", binding.kind == .connector,
              let package = state.installed?[binding.component], package.manifest.id == "calendar",
              let basis = request.basis, basis.allows(binding, package: package),
              basis.epoch(for: binding) == state.componentEpoch(binding),
              request.scope.areaID == binding.area, request.scope.projectID == record.proposal.projectID,
              !source.localOnly || basis.target.provider.isLocal else { throw ComponentAdapterError.denied }
        let operations = try ComponentContextRead.available(binding, package: package, state: state, basis: basis, offset: 0)
        guard let schedule = operations.first(where: { $0.id == "schedule" })?.descriptor,
              schedule["effects"]?.strings == ["read"], schedule["execution"]?["adapter"] == .string("javascript"),
              schedule["execution"]?["reads"]?.strings == ["list"], schedule["execution"]?["proposes"] == .string("commit")
        else { throw ComponentAdapterError.denied }
        for name in ["list","commit"] {
            guard let descriptor = operations.first(where: { $0.id == name })?.descriptor,
                  let storage = descriptor["execution"], storage["adapter"] == .string("storage"),
                  storage["slot"] == .string("calendar"), storage["action"] == .string(name),
                  storage["collection"] == .string("events"),
                  let effects = descriptor["effects"]?.strings,
                  name == "list" ? effects == ["read"] :
                    (effects.contains("update") && Set(effects).isSubset(of: ["create", "update"])),
                  try state.grantedDataset(binding, execution: storage).id == source.id
            else { throw ComponentAdapterError.denied }
        }
        if case .addTravelEvent(let reference) = record.proposal.action {
            guard let pin = state.context.requests[record.sourceTaskID],
                  operations.first(where: { $0.id == "commit" })?.descriptor["effects"]?.strings.contains("create") == true
            else { throw ComponentAdapterError.denied }
            let draft = try TravelCalendarHandoff(reference: reference, target: record.targetAreaID, request: pin, state: state)
            guard draft.source == source else { throw ComponentAdapterError.denied }
            self.init(departure: draft.event, revision: source.version)
            return
        }
        guard case .shiftEvent(let minutes) = record.proposal.action else { throw ComponentAdapterError.denied }
        let event = try RecordWorkspaceAdapter.calendarEvent(source, in: state)
        try self.init(event: event, revision: source.version, minutes: minutes)
    }

    func check(payload: CJ, id: UUID, request: ContextRequest, binding: ComponentBinding, in state: ServerState) throws {
        guard let operation = payload["operation"]?.stringValue, ["schedule", "commit"].contains(operation),
              let input = payload["input"], payload["actionKey"]?.stringValue == request.handoffDigest,
              payload["readOnly"] == .bool(operation == "schedule"), payload["area"]?.uuid == binding.area,
              payload["revisions"] == (try state.revisions(binding)) else { throw ComponentAdapterError.denied }
        try check(operation: operation, input: input)
        let identity = try TaskBasis.fingerprint([request.taskID.uuidString, binding.id.uuidString,
                                                  operation, TaskBasis.fingerprint(input)])
        guard id == (try OperationGateway.operationID(identity)) else { throw ComponentAdapterError.denied }
        let rows = state.agentReceipts(request.taskID)
        if !rows.isEmpty {
            guard operation == "commit", rows.count == 1, let (key, row) = rows.first, key == id,
                  row["digest"]?.text == (try TaskBasis.fingerprint(payload)),
                  row["device"]?.uuid == request.deviceID, row["generation"]?.uuid == binding.generation,
                  row["status"] == .string("waiting") || row["status"] == .string("dispatching"),
                  let time = row["timestamp"]?.intValue, Date().timeIntervalSince1970 < Double(time) + 300
            else { throw ComponentAdapterError.denied }
        }
    }

    static func execute(_ execution: AreaHandoffExecution, record: AreaHandoffRecord,
                        request: ContextRequest) async throws -> UUID {
        let state = await execution.store.snapshot()
        _ = try state.checkedHandoff(for: execution.claim)
        guard let id = record.proposal.source.binding, let digest = request.handoffDigest,
              let settings = state.components.settings[id] else { throw ComponentAdapterError.denied }
        let binding = try state.activeBinding(id)
        let move = try Self(record, binding: binding, request: request, in: state)
        let receipts = state.agentReceipts(request.taskID)
        if receipts.isEmpty {
            guard execution.claim.run.hadComponentReview != true, record.receipt == nil else {
                throw ComponentAdapterError.denied
            }
            if case .addTravelEvent = record.proposal.action {
                // The reviewed create is already complete. Do not let a
                // script generate a different identifier or another event.
                _ = try await execution.operations.invokeAgent(store: execution.store, request: request,
                    binding: binding, operation: "commit", input: move.commit, host: execution.gateway.host,
                    delivery: execution.delivery, requestKey: digest)
                throw ComponentAdapterError.denied
            }
            // The real script reads the exact version, then proposes commit.
            // The gateway independently checks both payloads before review.
            _ = try await execution.operations.invokeAgent(store: execution.store, request: request,
                binding: binding, operation: "schedule", input: move.schedule, host: execution.gateway.host,
                delivery: execution.delivery, requestKey: digest)
            throw ComponentAdapterError.denied
        }
        guard receipts.count == 1, let (key, row) = receipts.first else { throw ComponentAdapterError.denied }
        if ["dispatching","unknown"].contains(row["status"]?.text) { throw UnconfirmedEffect() }
        guard execution.claim.run.hadComponentReview == true, record.receipt == key,
              row["status"] == .string("waiting"), row["approved"] == .bool(true),
              let approver = row["approver"]?.uuid, let payload = row["payload"],
              row["operation"] == .string("commit"), row["binding"]?.uuid == binding.id
        else { throw ComponentAdapterError.denied }
        try state.requirePairedDevice(approver)
        try move.check(payload: payload, id: key, request: request, binding: binding, in: state)
        let call = ComponentInvocation(device: request.deviceID, source: .agent(request), binding: binding,
            payload: payload, settings: settings, id: key, store: execution.store, gateway: execution.operations,
            host: execution.gateway.host, areaEpoch: request.basis?.epoch(for: binding), delivery: execution.delivery)
        _ = try await call.executeAgent(approval: true)
        let final = await execution.store.snapshot()
        guard final.components.receipts[key]?["status"] == .string("ok"),
              final.handoff(forTargetTask: request.taskID)?.receipt == key,
              final.handoff(forTargetTask: request.taskID)?.status == .completed else { throw UnconfirmedEffect() }
        return key
    }
}
