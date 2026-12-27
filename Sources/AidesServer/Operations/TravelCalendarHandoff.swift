import AidesCore
import Foundation

/// Validate a user's explicit new event without searching private datasets,
/// reading them into Chat, or relying on a pre-existing target event.
struct TravelCalendarHandoff {
    let event: TravelEvent
    let source: WorkspaceSource

    private static func authorized(_ component: InstalledComponent, id: String) -> Bool {
        guard component.manifest.id == id, let digest = component.digest else { return false }
        #if DEBUG
        if component.github == nil { return (try? TaskBasis.fingerprint(component.hashes)) == digest }
        #endif
        return component.github?.official == true && component.github?.digest == digest &&
            component.github?.version == component.manifest.version &&
            component.github?.repository.lowercased() == "aides-project/comp-" + id
    }

    private static func owner(_ component: String, entry: String, area: UUID,
                              in state: ServerState) throws -> ComponentBinding {
        let matches = (state.bindings ?? []).filter { grant in
            guard grant.kind == .connector, grant.area == area, grant.entry == entry, grant.projects.isEmpty,
                  let package = state.installed?[grant.component] else { return false }
            return authorized(package, id: component)
        }
        guard matches.count == 1, let selected = matches.first else { throw AreaHandoffIntent.Issue.ambiguous }
        return try state.activeBinding(selected.id)
    }

    init(intent: AreaHandoffIntent, request: ContextRequest, state: ServerState) throws {
        let denied = AreaHandoffIntent.Issue.unavailable
        guard case .addTravelEvent(let reference) = intent.action,
              let area = request.scope.areaID, let target = intent.area, target != area,
              let workspace = state.workspaceID, request.scope.workspaceID == workspace,
              request.scope.projectID == nil, request.selection?.workspaceSources?.isEmpty != false,
              request.basis?.target.provider.isLocal == true, request.handoffDigest == nil,
              let frozen = request.basis?.workspaceRead?.frozen(for: RecordWorkspaceAdapter()) else { throw denied }

        let travel = try Self.owner("travel", entry: "itinerary", area: area, in: state)
        guard request.basis?.epoch(for: travel) == state.componentEpoch(travel) else { throw denied }
        let (event, proofs) = try Self.confirmed(travel, in:state) { candidate in
            candidate.reference == reference && candidate.description == intent.query
        }
        let calendar = try Self.owner("calendar", entry: "calendar", area: target, in: state)
        guard let definition = state.installed?[calendar.component]?.definition(calendar),
              let list = definition["operations"]?.list.first(where: { $0["id"] == .string("list") })?["execution"],
              list["slot"] == .string("calendar"), list["action"] == .string("list"),
              list["adapter"] == .string("storage"), list["collection"] == .string("events"),
              state.components.settings[calendar.id]?["operations"]?.strings.contains("list") == true else { throw denied }
        let access = try state.storageAccess(calendar, execution: list)
        let destination = access.dataset
        guard access.projection == nil, destination.manager?.uuidString == calendar.component,
              destination.revision >= 0, destination.revision < Int.max,
              try frozen["record/" + destination.id.uuidString] == RecordDatasetSearch(destination.id, in: state).stamp,
              destination.records["events"]?.contains(where: { $0["id"] == event.record["id"] }) != true
        else { throw denied }
        self.event = event
        let seal = try TaskBasis.fingerprint(proofs + [reference, TaskBasis.fingerprint(event.record),
            TaskBasis.fingerprint(calendar), TaskBasis.fingerprint(state.components.settings[calendar.id])])
        source = try WorkspaceSourceAuth(state).issue(WorkspaceSource(workspace: workspace, area: target,
            kind: .record, id: destination.id, version: destination.revision, position: "new-travel-event",
            fingerprint: seal, binding: calendar.id, generation: calendar.generation, localOnly: true))
    }

    private static func confirmed(_ travel:ComponentBinding, in state:ServerState,
                                  accept:(TravelEvent) -> Bool) throws -> (TravelEvent, [String]) {
        let denied = AreaHandoffIntent.Issue.unavailable
        guard let package = state.installed?[travel.component],
              let operations = package.definition(travel)?["operations"]?.list else { throw denied }
        var proofs = [String]()
        var sets = [ComponentDataset]()
        for name in ["trips", "items"] {
            guard let op = operations.first(where: { $0["id"] == .string(name) }),
                  OperationEligibility.permits(op, "view"),
                  let read = op["execution"], read["adapter"] == .string("storage"),
                  read["slot"] == .string("itinerary"), read["collection"] == .string(name),
                  read["action"] == .string("list") else { throw denied }
            let grant = try LocalDatasetUse.grant(op, binding: travel, state: state)
            let access = try state.storageAccess(travel, execution: read)
            guard access.projection == nil, access.dataset.manager?.uuidString == travel.component,
                  grant.allowed.contains(.display), grant.expiresAt > .now else { throw denied }
            proofs += grant.sources.sorted()
            sets.append(access.dataset)
        }
        guard let set = sets.first, set.id == sets.last?.id else { throw denied }
        let active = Set((set.records["trips"] ?? []).compactMap { row in
            row["archived"] == .bool(false) ? row["id"]?.uuid : nil
        })
        let events = (set.records["items"] ?? []).compactMap { row -> TravelEvent? in
            guard let trip = row["trip"]?.uuid, active.contains(trip),
                  let candidate = TravelEvent(item: row, connector: travel.id),
                  accept(candidate) else { return nil }
            return candidate
        }
        guard events.count == 1, let event = events.first else { throw denied }
        return (event, proofs)
    }

    /// A same-Area gesture authorizes only an exact new generic departure.
    /// This never enables general retention of a private text selection.
    static func localPin(travel:ComponentBinding, calendar:ComponentBinding, page:ComponentBinding,
                         input:CJ, state:ServerState) throws -> String {
        let denied = ComponentAdapterError.denied
        guard travel.area == calendar.area, travel.entry == "itinerary", calendar.entry == "calendar",
              page.entry == "itinerary", let package = state.installed?[travel.component],
              authorized(package,id:"travel"), let target = state.installed?[calendar.component],
              authorized(target,id:"calendar"), let rows = input["records"]?.list, rows.count == 1,
              let record = rows.first, input.objectValue?.count == 2,
              let list = target.definition(calendar)?["operations"]?.list.first(where:{ $0["id"] == .string("list") })?["execution"],
              list["slot"] == .string("calendar"), list["action"] == .string("list"),
              list["adapter"] == .string("storage"), list["collection"] == .string("events"),
              state.components.settings[calendar.id]?["operations"]?.strings.contains("list") == true else { throw denied }
        let access = try state.storageAccess(calendar, execution:list)
        guard access.projection == nil, access.dataset.manager?.uuidString == calendar.component,
              input["revision"] == .int(access.dataset.revision),
              access.dataset.records["events"]?.contains(where: { $0["id"] == record["id"] }) != true else { throw denied }
        let (event, proofs) = try confirmed(travel,in:state) { $0.record == record }
        return try TaskBasis.fingerprint(proofs + [event.reference, state.pageGrant(page,travel)])
    }
}
