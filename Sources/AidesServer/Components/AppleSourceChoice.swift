import AidesCore
import Foundation
import Vapor

/// One user's request to open a native picker on a particular Mac. This is
/// transient server state, not a grant. Only saveBinding may redeem it.
struct AppleSourceChoice: Sendable {
    let invocation: AppleInvocation
    let proposal: ComponentBinding
    let scope: CJ
    let installationGeneration: UUID
    let areaEpoch: UUID?
    let revision: Int
    let expires = ContinuousClock.now + .seconds(300)
    private(set) var result: AppleResult?

    init(_ input: CJ, from device: UUID, in state: ServerState, registry: ComponentRegistry) throws {
        guard let raw = input["scope"], raw == AppleSourceScope.project(raw),
              try JSONEncoder().encode(raw).count <= 16_384,
              let workspace = state.workspaceID, input["workspaceID"]?.uuid == workspace,
              let revision = state.contextRevision, revision == input["revision"]?.intValue,
              let installation = raw["installation"]?.uuid, let entry = raw["entry"]?.stringValue,
              let area = raw["area"]?.uuid, let target = input["target"]?.uuid,
              raw["kind"] == .string("connector"), raw["enabled"] == .bool(true),
              let package = state.installed?[installation.uuidString], package.installation == installation,
              let generation = package.generation, input["generation"]?.uuid == generation
        else { throw Abort(.conflict) }
        try state.requirePairedDevice(device)
        try state.requirePairedDevice(target)
        try state.requireMember(installation.uuidString, in: area)
        _ = try package.appleProvenance()
        try package.requireClient(input)
        let proposal: ComponentBinding
        if raw["id"] != nil || raw["version"] != nil {
            guard let existing = state.bindings?.first(where: { $0.id == raw["id"]?.uuid }),
                  existing.kind == .connector, existing.entry == entry, existing.component == installation.uuidString,
                  existing.area == area, existing.version == raw["version"]?.intValue
            else { throw Abort(.conflict) }
            proposal = existing
        } else {
            proposal = ComponentBinding(area: area, component: installation.uuidString, kind: .connector, entry: entry)
        }
        guard let definition = package.definition(proposal),
              let projects = raw["projects"]?.arrayValue,
              projects.allSatisfy({ id in state.app.projects.contains { $0.id == id.uuid && $0.areaID == area } }),
              raw["connection"] == nil || (raw["connection"]?.uuid.flatMap { state.components.connections[$0] }).map({
                  $0["installation"]?.uuid == installation && $0["entry"] == .string(entry)
              }) == true,
              raw["appleCloud"] == nil || raw["appleCloud"]?.boolValue != nil,
              raw["appleCloud"] != .bool(true) || raw["eligible"] == .bool(true),
              raw["expires"] == nil || (raw["expires"]?.intValue ?? 0) > Int(Date.now.timeIntervalSince1970)
        else { throw Abort(.forbidden) }

        let allowed = Set(definition["operations"]?.list.compactMap { $0["id"]?.stringValue } ?? [])
        let operations = try raw.packageArray("operations", "scope", choices: allowed)
        let actions = AppleSourceScope.operations(definition).filter { operations.contains($0["id"]?.text ?? "") }
        let routes = try actions.map { op -> AppleRoute in
            guard let caller = op["availability"]?.strings.first,
                  let route = AppleRoute.resolve(op, caller: caller) else { throw Abort(.forbidden) }
            return route
        }
        guard Set(operations).count == operations.count, let profile = routes.first?.profile,
              routes.allSatisfy({ $0.profile == profile }),
              raw["appleCloud"] != .bool(true) || actions.contains(where: {
                  $0["availability"]?.strings.contains("agent") == true
              }) else { throw Abort(.forbidden) }
        try registry.verifyContents(package)
        self.revision = revision
        self.proposal = proposal
        self.scope = raw
        installationGeneration = generation
        areaEpoch = state.componentEpoch(proposal.component, in: area)
        // Reserve the actual future identity. File bookmarks on the target
        // can be sealed to it immediately, even for a new connector.
        invocation = AppleInvocation(workspace: workspace, origin: device, host: state.devices?.host, approver: nil,
            target: target, area: area, project: nil, component: package.manifest.id, installation: installation,
            binding: proposal.id, generation: UUID(), resource: "", profile: profile, operation: "selectSource",
            input: .object(["actions": .array(routes.map { .string($0.operation) })]),
            mutation: false, authorization: true)
    }

    func check(_ state: ServerState, committing: Bool = false) throws {
        let call = invocation
        try state.requirePairedDevice(call.origin)
        try state.requirePairedDevice(call.target)
        try state.requireMember(proposal.component, in: call.area)
        let old = state.bindings?.first { $0.id == call.binding }
        guard expires > .now, state.workspaceID == call.workspace, state.devices?.host == call.host,
              state.componentEpoch(proposal.component, in: call.area) == areaEpoch,
              state.installed?[proposal.component]?.generation == installationGeneration,
              state.contextRevision == revision + (committing ? 1 : 0),
              old?.version == scope["version"]?.intValue, old?.generation == proposal.generation
        else { throw Abort(.conflict) }
    }

    mutating func finish(_ reply: AppleResult) {
        guard result == nil else { return }
        if let value = reply.value {
            func valid(_ key: String, limit: Int) -> Bool {
                guard let text = value[key]?.stringValue, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                      text.utf8.count <= limit, text.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil,
                      !text.hasPrefix("/"), !text.hasPrefix("~"), !text.contains("://"),
                      !text.lowercased().hasPrefix("file:") else { return false }
                return true
            }
            guard value.objectValue?.count == 2, valid("resourceID", limit: 1024), valid("label", limit: 256) else {
                result = AppleResult(failure: .invalid)
                return
            }
        }
        result = reply
    }

    var response: CJ {
        var row: [String:CJ] = ["ticket": .id(invocation.id), "target": .id(invocation.target)]
        row["failure"] = result?.failure.map { .string($0.rawValue) }
        row["label"] = result?.value?["label"]
        return .object(row)
    }
}

extension ServerState {
    /// Disabling or removing all Apple operations revokes the grant, including
    /// on an offline target. Re-enabling never inherits an old source.
    mutating func bindAppleSource(_ raw: CJ, to binding: ComponentBinding, definition: CJ?,
                                  device: UUID, fields: inout [String:CJ]) throws -> UUID? {
        let operations = AppleSourceScope.operations(definition)
        let prior = components.settings[binding.id]?["apple"]
        guard raw["apple"] == nil else { throw Abort(.forbidden) }
        guard !operations.isEmpty || prior != nil else {
            guard raw["appleTicket"] == nil, raw["appleCloud"] == nil else { throw Abort(.forbidden) }
            return nil
        }
        let selected = Set(raw["operations"]?.strings ?? [])
        let actions = operations.compactMap { $0["id"]?.stringValue }.filter(selected.contains)
        if prior != nil { cancelComponentReviews([binding.id]) }
        let resources = (fields["resources"]?.strings ?? []).filter { $0 != "apple" }
        fields["resources"] = .array(resources.map(CJ.string))
        guard binding.enabled, !actions.isEmpty else {
            guard raw["appleTicket"] == nil else { throw Abort(.badRequest) }
            return nil
        }
        guard let id = raw["appleTicket"]?.uuid, let choice = context.appleChoices[id],
              choice.invocation.origin == device, choice.scope == AppleSourceScope.project(raw),
              let value = choice.result?.value, choice.invocation.input["actions"]?.strings == actions
        else { throw Abort(.forbidden) }
        try choice.check(self, committing: true)
        guard binding.id == choice.invocation.binding else { throw Abort(.conflict) }
        fields["resources"] = .array((resources + ["apple"]).map(CJ.string))
        fields["apple"] = .object([
            "profile": .string(choice.invocation.profile), "device": .id(choice.invocation.target),
            "grant": .id(UUID()), "resource": try .string(value.field("resourceID")),
            "revision": .int(binding.version + 1), "label": try .string(value.field("label")),
            "cloud": .bool(raw["appleCloud"] == .bool(true)), "actions": .array(actions.map(CJ.string))
        ])
        context.appleChoices[id] = nil
        return choice.invocation.generation
    }
}
