import AidesCore
import Foundation
import Vapor

/// A pending native selection belongs to the requesting device. It is never
/// serialized, included in normal synchronization or interpreted as a path.
struct ResourceChoice: Sendable {
    let id = UUID()
    let requester: UUID
    let workspace: UUID
    let target: UUID
    let area: UUID
    let purpose: String
    let request: CJ
    let stamp: String
    var expires = ContinuousClock.now + .seconds(600)
    var status = "pending"
    var pin: ComponentFilePin?
    var remoteLeaf: String?
    var projectGrant: ProjectGrant?
    var sourceGeneration: UUID?
    var programs = [String:String]()

    init(_ input: CJ, device: UUID, state: ServerState) throws {
        guard let workspace = state.workspaceID, try JSONEncoder().encode(input).count <= 8192 else {
            throw Abort(.badRequest)
        }
        requester = device
        self.workspace = workspace
        target = try input.identifier("target")
        area = try input.identifier("area")
        purpose = try input.field("purpose")
        request = input
        stamp = try Self.validate(input, state: state)
        try check(state)
    }

    var response: CJ {
        var fields = request.objectValue ?? [:]
        fields["op"] = nil
        fields["id"] = .id(id)
        fields["requester"] = .id(requester)
        fields["status"] = .string(status)
        if let pin, status == "ready", request["sheet"] == nil {
            fields["name"] = .string(pin.name ?? pin.root.lastPathComponent)
        }
        if let remoteLeaf, status == "ready" { fields["name"] = .string(remoteLeaf) }
        return .object(fields)
    }

    static func host(_ id: UUID, in state: ServerState) throws {
        try state.requirePairedDevice(id)
        guard state.devices?.host == id,
              state.devices?.uniqueProfile(id)?.verifiedHost == true
        else { throw Abort(.forbidden) }
    }

    /// Resolve the running App Server's identity for an ordinary tool proposal.
    /// Desktop heartbeats and file sharing govern client-side operations only.
    /// A requester never acquires the host's picker or local handoff privileges.
    static func executionHost(for requester: UUID, in state: ServerState) throws -> UUID {
        try state.requirePairedDevice(requester)
        guard state.workspaceID != nil, let board = state.devices, let executor = board.host
        else { throw Abort(.serviceUnavailable) }
        try host(executor, in: state)
        guard state.tokenOwners.values.contains(requester), state.tokenOwners.values.contains(executor)
        else { throw Abort(.forbidden) }
        guard board.uniqueProfile(executor)?.version == 1 else { throw Abort(.serviceUnavailable) }
        return executor
    }

    func check(_ state: ServerState) throws {
        try state.requirePairedDevice(requester)
        if purpose == "projectEditFolder", target != state.devices?.host {
            guard state.context.remoteEdits.available(target, state: state) else { throw Abort(.serviceUnavailable) }
        } else {
            try Self.host(target, in: state)
        }
        guard state.workspaceID == workspace, ContinuousClock.now < expires,
              try Self.validate(request, state: state) == stamp else { throw Abort(.conflict) }
    }

    private static func validate(_ input: CJ, state: ServerState) throws -> String {
        let common = "op target purpose area reuse"
        let area = try input.identifier("area")
        let purpose = try input.field("purpose")
        try state.requireArea(area)
        if input["reuse"] != nil { _ = try input.identifier("reuse") }
        if purpose == "projectEditFolder" {
            // A fresh, device-local selection is mandatory. In particular,
            // a check folder cannot be reused as a model-readable subtree.
            try input.fields("op target purpose area project previous access", purpose)
            let project = try input.identifier("project")
            guard state.app.projects.contains(where: { $0.id == project && $0.areaID == area }),
                  input["previous"] == nil || input["previous"]?.uuid != nil,
                  state.editFolders?[project]?.binding.revision == input["previous"]?.uuid,
                  (try? ProjectEditAccess.selection(input["access"])) != nil else { throw Abort(.conflict) }
            return try TaskBasis.fingerprint([TaskBasis.fingerprint(input),
                                              state.editRevisions?[project]?.uuidString ?? ""])
        }
        if purpose == "projectEdit" {
            // Script/report access is not permission to read arbitrary
            // project files. Selection is explicit and scoped to this run.
            try input.fields("op target purpose area project binding run folder", purpose)
            let project = try input.identifier("project")
            let run = try input.identifier("run")
            guard input["folder"]?.boolValue != nil,
                  let grant = state.checkFolders?[project], grant.workspace == state.workspaceID,
                  grant.grantor == input["target"]?.uuid, grant.binding.platform == .trustedMac,
                  grant.binding.id == input["binding"]?.uuid, grant.project == project, grant.area == area,
                  state.app.projects.contains(where: { $0.id == project && $0.areaID == area }),
                  let task = state.runs.first(where: { $0.id == run && $0.status == .completed }),
                  let chat = state.app.chats.first(where: { $0.id == task.chatID && $0.archivedAt == nil }),
                  chat.projectID == project, chat.areaID == area, state.context.mail[run] == nil,
                  chat.messages.contains(where: task.matches),
                  chat.messages.contains(where: { $0.id == run && $0.role == .assistant && $0.privateReplyExpiry == nil })
            else { throw Abort(.conflict) }
            try grant.recheck()
            return try TaskBasis.fingerprint([TaskBasis.fingerprint(grant), chat.id.uuidString,
                                              task.inputMessageID.uuidString, chat.approval?.version.uuidString ?? "",
                                              state.editRevisions?[project]?.uuidString ?? ""])
        }
        if purpose == "project" {
            try input.fields(common + " project previous platform canReport", "project")
            let project = try input.identifier("project")
            guard state.app.projects.contains(where: { $0.id == project && $0.areaID == area }),
                  input["previous"] == nil || input["previous"]?.uuid != nil,
                  state.checkFolders?[project]?.binding.id == input["previous"]?.uuid,
                  let platform = ProjectPlatform(rawValue: try input.field("platform")),
                  let reports = input["canReport"]?.boolValue, !reports || platform != .untrustedMac
            else { throw Abort(.conflict) }
            return try TaskBasis.fingerprint(state.checkFolders?[project])
        }
        let connector = common + " installation entry binding version projects connection"
        let installation = try input.identifier("installation").uuidString
        let entry = try input.field("entry")
        try state.requireMember(installation, in: area)
        guard let package = state.installed?[installation], package.github?.retired != true, let generation = package.generation,
              let connectorEntry = package.manifest.connectors?.first(where: { $0.id == entry }),
              let definition = package.definitions?[connectorEntry.entry],
              let operations = definition["operations"]?.arrayValue else { throw Abort(.forbidden) }
        var proof = [generation.uuidString, state.componentEpoch(installation, in: area)?.uuidString ?? ""]
        if input["binding"] != nil || input["version"] != nil {
            let id = try input.identifier("binding")
            guard let binding = state.bindings?.first(where: { $0.id == id }), binding.kind == .connector,
                  binding.component == installation, binding.entry == entry, binding.area == area,
                  binding.version == input["version"]?.intValue else { throw Abort(.conflict) }
            if let original = state.components.settings[id]?["connection"]?.uuid {
                proof.append(try state.connectionLease(original).uuidString)
            }
            proof.append(try TaskBasis.fingerprint(binding))
        }
        if input["connection"] != nil {
            let key = try input.identifier("connection")
            guard let row = state.components.connections[key], row["installation"]?.uuid == package.installation,
                  row["entry"]?.text == entry else { throw Abort(.forbidden) }
            proof.append(try state.connectionLease(key).uuidString)
            proof.append(try TaskBasis.fingerprint(row))
        }
        if let projects = input["projects"] {
            guard let array = projects.arrayValue, array.allSatisfy({ item in
                state.app.projects.contains { $0.id == item.uuid && $0.areaID == area }
            }) else { throw Abort(.forbidden) }
        }
        if purpose == "directory" {
            try input.fields(connector, "directory")
            guard operations.contains(where: { op in
                let execution = op["execution"]
                return ["files","cli"].contains(execution?["adapter"]?.text ?? "") ||
                    (execution?["adapter"] == .string("mcp") && execution?["program"] != nil) ||
                    (execution?["adapter"] == .string("host") && execution?["capability"] == .string("command"))
            }) else { throw Abort(.forbidden) }
        } else {
            try input.fields(connector + " resource folder actions sheet cell", "file")
            guard HostFileSelection.roles.contains(purpose), let folder = input["folder"]?.boolValue,
                  let resource = input["resource"]?.stringValue, !resource.isEmpty, resource.utf8.count <= 512,
                  let raw = input["actions"]?.arrayValue, let strings = input["actions"]?.strings,
                  raw.count == strings.count, !strings.isEmpty, Set(strings).count == strings.count,
                  operations.contains(where: {
                      $0["execution"]?["adapter"] == .string("host") &&
                      ["file","format"].contains($0["execution"]?["capability"]?.text ?? "")
                  }) else { throw Abort(.badRequest) }
            let actions = Set(strings)
            if let expected = ComponentCellMetric.resource(in: definition) {
                guard purpose == "source", !folder, resource == expected, actions == ["metric"],
                      try ComponentCellMetric(sheet: input.field("sheet"), cell: input.field("cell")).isValid
                else { throw Abort(.forbidden) }
            } else {
                guard input["sheet"] == nil, input["cell"] == nil,
                      purpose == "output" ? folder && actions == ["create"] :
                        actions.isSubset(of: ["list","read","move","update","delete","transfer"]),
                      !actions.contains("transfer") || actions.contains("read") else { throw Abort(.forbidden) }
                if operations.contains(where: { $0["execution"].map(LogHost.handles) == true }) {
                    guard purpose == "source", actions == (folder ? ["read","list"] : ["read"])
                    else { throw Abort(.forbidden) }
                }
            }
        }
        return try TaskBasis.fingerprint(proof)
    }
}

extension ServerState {
    mutating func revokeResourceChoices(for device: UUID) {
        context.fileLocationTickets.revoke(device: device)
        revokeCopyApprovals([], device: device)
        context.appleChoices = context.appleChoices.filter { _, choice in
            choice.invocation.origin != device && choice.invocation.target != device && choice.expires > .now
        }
        context.resourceChoices = context.resourceChoices.filter { _, value in
            value.target != device && value.requester != device && value.expires > .now
        }
    }
}
