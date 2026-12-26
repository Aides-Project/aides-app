import AidesCore
import Foundation

/// A small host-owned allowlist. A manifest's "read" effect is insufficient:
/// no script, HTTP template, body preview, sync, or transfer can be selected.
enum WorkspaceListProfile: String, Sendable {
    case calendar = "apple.calendar", reminders = "apple.reminders"
    case fastmail, outlook, icloud, imap, gmail, onedrive, webdav, googledrive

    var apple: Bool { self == .calendar || self == .reminders }
    var mail: Bool { [.fastmail, .outlook, .icloud, .imap, .gmail].contains(self) }
    var operation: String { apple ? "list" : mail ? "inbox" : "browse" }

    init?(_ op: CJ) {
        guard let exec = op["execution"], let id = exec["profile"]?["id"]?.stringValue,
              let profile = Self(rawValue: id), op["id"] == .string(profile.operation),
              exec["adapter"] == .string("host"), exec["version"] == .int(1),
              exec["action"] == .string("read"), exec["proposes"] == nil,
              exec["capability"] == .string(profile.apple ? "apple" : "service"),
              op["verification"] == nil, op["output"]?["properties"]?["contentPreview"] == nil,
              OperationEligibility.permits(op, "view"),
              op["effects"]?.strings == (profile.apple ? ["read"] : ["read", "outbound"])
        else { return nil }
        self = profile
    }

    /// Host-selected window, never a query, mailbox ID, path or cursor from
    /// another Area. Filter provider metadata locally after the read.
    func input(resource: String?, now: Date = .now) -> CJ {
        if self == .calendar {
            let day = floor(now.timeIntervalSince1970 / 86400) * 86400
            func date(_ offset: Double) -> CJ {
                .string(Date(timeIntervalSince1970: day + 86400 * offset).ISO8601Format())
            }
            return .object(["start": date(-7), "end": date(31)])
        }
        return .object(resource.map { ["resource": CJ.string($0)] } ?? [:])
    }
}

struct ExternalWorkspaceGrant: Sendable {
    let profile: WorkspaceListProfile
    let workspace: UUID
    let binding: ComponentBinding
    let page: ComponentBinding
    let operation: CJ
    let settings: CJ
    let dataSource: String
    let device: UUID
    let account: UUID?
    let resources: [String?]
    let stamp: String

    static func supported(_ binding: ComponentBinding, in state: ServerState) -> WorkspaceListProfile? {
        guard binding.kind == .connector, let definition = state.installed?[binding.component]?.definition(binding),
              let operations = definition["operations"]?.arrayValue else { return nil }
        return operations.compactMap(WorkspaceListProfile.init).first
    }

    init(_ id: UUID, in state: ServerState) throws {
        let denied = ComponentAdapterError.denied
        let binding = try state.activeBinding(id)
        guard let workspace = state.workspaceID, binding.generation != nil,
              let package = state.installed?[binding.component], package.generation != nil,
              let definition = package.definition(binding), let profile = Self.supported(binding, in: state),
              let op = definition["operations"]?.list.first(where: { $0["id"] == .string(profile.operation) }),
              WorkspaceListProfile(op) == profile, state.connectionEnabled(for: id),
              let settings = state.components.settings[id],
              settings["operations"]?.strings.contains(profile.operation) == true else { throw denied }

        // Pick only a registered automatic list for this exact connector. A
        // second layout of the same grant cannot add resources or operations.
        let pages = (state.bindings ?? []).filter { item in
            item.kind == .view && item.component == binding.component && item.area == binding.area &&
            item.projects.count <= 1 && item.generation != nil &&
            state.components.settings[item.id]?["connector"] == .id(id) &&
            (try? state.activeBinding(item.id)) != nil && (try? state.pageConnector(item).id) == id &&
            package.definition(item)?["dataSources"]?.list.contains {
                $0["operation"] == .string(profile.operation)
            } == true
        }
        guard let page = pages.min(by: { $0.id.uuidString < $1.id.uuidString }),
              pages.allSatisfy({ $0.projects == page.projects }),
              try state.chatArea(page.area, projectID: page.projects.first) == page.area,
              let dataSource = package.definition(page)?["dataSources"]?.list.first(where: {
                  $0["operation"] == .string(profile.operation)
              })?["id"]?.stringValue else { throw denied }

        if profile.apple {
            guard settings["connection"] == nil else { throw denied }
            let source = try AppleHost.selection(op, caller: "view", binding: binding, settings: settings, state: state)
            device = source.device
            resources = [nil]
            account = nil
        } else {
            guard let connection = settings["connection"]?.uuid, let row = state.components.connections[connection],
                  binding.entry == profile.rawValue, op["connection"] == .string(profile.rawValue),
                  row["entry"] == .string(binding.entry), row["installation"] == .string(binding.component),
                  let host = state.devices?.host, row["owner"]?.uuid == host,
                  ContentUse.mail(op["execution"] ?? .null, account: row) == profile.mail,
                  DriveUse.matches(op["execution"] ?? .null, account: row) == (profile == .googledrive)
            else { throw denied }
            try state.checkConnection(row, id: connection, operation: op, definition: definition)
            try state.requireDeviceParticipant(host)
            let principal = try HostAccount.decode(row)
            let routes = ServiceHost.adapters.flatMap { $0.routes }.filter {
                $0.profile == profile.rawValue && $0.operation == profile.operation
            }
            guard routes.count == 1, let route = routes.first, route.action == "read",
                  route.callers.contains("view"), route.origin == principal.origin,
                  route.methods.contains(principal.method), route.scopes.isSubset(of: principal.scopes)
            else { throw denied }
            if profile.mail {
                resources = [nil]
            } else {
                let values = AppleSourceGrant.ordinaryResources(settings)
                guard !values.isEmpty, values.count <= 16, Set(values).count == values.count else { throw denied }
                resources = values.map(Optional.some)
            }
            account = connection
            device = host
        }
        self.workspace = workspace
        self.profile = profile
        self.binding = binding
        self.page = page
        self.operation = op
        self.settings = settings
        self.dataSource = dataSource
        stamp = try TaskBasis.fingerprint([state.pageGrant(page, binding), TaskBasis.fingerprint(op),
            device.uuidString, dataSource, String(state.context.resourceHandoffFloor.timeIntervalSince1970)])
    }

    /// Recheck the initiating device/task *and* the source separately. Never
    /// change a task's Area, selected connectors, target, or approval.
    func check(_ access: WorkspaceReadAccess, in state: ServerState) throws {
        let denied = ComponentAdapterError.denied
        guard workspace == access.scope.workspaceID, access.includes(.external, area: binding.area),
              try Self(binding.id, in: state).stamp == stamp else { throw denied }
        try state.requirePairedDevice(access.device)
        guard let request = access.request else {
            guard !access.handoff else { throw denied }
            return
        }
        let principal = try access.gateway.policy.scope(for: request, in: state)
        guard principal.device == access.device, request.scope == access.scope,
              access.frozen?[binding.id.uuidString] == stamp,
              request.deviceTurn?.clarify != true, request.handoffDigest == nil,
              request.deviceTurn?.target == nil || request.deviceTurn?.target == device,
              state.context.mail[request.taskID] == nil else { throw denied }
        if access.handoff {
            let intent = try state.workspaceHandoffIntent(request)
            guard access.local, case .markRead = intent.action, profile.mail, profile != .gmail,
                  access.area == binding.area, principal.area != binding.area else { throw denied }
            return
        }
        // A View-only mail/Drive list never becomes a model tool. Agent
        // reads of those services use their own one-turn approval workflow.
        guard profile.apple, let basis = request.basis, access.local == basis.target.provider.isLocal,
              !binding.manual || basis.selectedConnectors?.contains(binding.id) == true,
              OperationEligibility.permits(operation, "agent"),
              ContentUse.permits(operation, account: nil, basis: basis, explicit: false) else { throw denied }
        _ = try AppleHost.selection(operation, caller: "agent", binding: binding, settings: settings,
                                    state: state, cloud: !access.local, target: request.deviceTurn?.target)
    }
}
