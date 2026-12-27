import AidesCore
import Foundation

/// A preference is never evidence of a usable grant. The latest reviewed set
/// is kept separately from live settings (a dependency can be offline). Only
/// semantic keys and digests are retained, never tokens or resource contents.
struct ActivationChoice: Codable, Sendable {
    let workspace: UUID
    let installation: UUID
    let area: UUID
    let kind: EntryKind
    let entry: String
    let binding: UUID?
    let version: String
    let reviewed: [String:String]
    let selected: Set<String>
    let enabled: Bool
    let removed: Bool
    var requiresReview: Bool?
    // A manual off switch is distinct from a grant retired by an upgrade,
    // account change or data transfer. Legacy choices have no generation.
    var disabledGeneration: UUID?
    // A dependency can be switched off while its consumer stays selected.
    // The disabled binding grants nothing, even if the dependency returns.
    var suspendedSelection: Bool?

    func matches(_ workspace: UUID, _ installation: UUID, _ area: UUID, _ kind: EntryKind, _ entry: String) -> Bool {
        self.workspace == workspace && self.installation == installation && self.area == area &&
            self.kind == kind && self.entry == entry
    }

    /// Preserve the exact identity used before the connector directory rename.
    /// Only for fingerprints of validated operations, never for file lookup.
    static func reviewedOperation(_ operation: CJ) -> CJ {
        let current = ComponentConnectorPaths.Root.current.scripts
        guard var fields = operation.objectValue, var execution = fields["execution"]?.objectValue,
              execution["adapter"] == .string("javascript"), let path = execution["script"]?.stringValue,
              path.hasPrefix(current), path.hasSuffix(".js"), ComponentPackagePath.valid(path)
        else { return operation }
        execution["script"] = .string(ComponentConnectorPaths.Root.legacy.scripts + path.dropFirst(current.count))
        fields["execution"] = .object(execution)
        return .object(fields)
    }

    static func signatures(_ definition: CJ?, package: InstalledComponent) throws -> [String:String] {
        var result = [String:String]()
        for op in definition?["operations"]?.list ?? [] {
            let id = try op.field("id")
            var scope = [String:CJ]()
            scope["operation"] = reviewedOperation(op)
            scope["connections"] = definition?["connections"]
            scope["resources"] = definition?["resources"]
            scope["configuration"] = definition?["configuration"]
            scope["datasets"] = definition?["datasets"]
            if let path = op["execution"]?["script"]?.stringValue {
                guard let digest = package.hashes[path] else { throw ComponentAdapterError.denied }
                scope["program"] = .string(digest)
            }
            result[id] = try TaskBasis.fingerprint(scope)
        }
        return result
    }
}

extension ServerState {
    private mutating func saveActivationChoice(_ choice: ActivationChoice) {
        if components.activationChoices == nil { components.activationChoices = [] }
        components.activationChoices?.removeAll {
            $0.matches(choice.workspace, choice.installation, choice.area, choice.kind, choice.entry) &&
                ($0.binding == choice.binding || $0.binding == nil)
        }
        components.activationChoices?.append(choice)
    }

    mutating func markActivationRemoved(_ binding: ComponentBinding) {
        guard let workspaceID, let installation = UUID(uuidString: binding.component) else { return }
        components.activationChoices?.removeAll { $0.binding == binding.id }
        // One tombstone per entry suffices. Never bring the retired source
        // back or retain a capability that could be used to reference it.
        let choice = ActivationChoice(workspace: workspaceID, installation: installation, area: binding.area,
                                      kind: binding.kind, entry: binding.entry, binding: nil,
                                      version: installed?[binding.component]?.manifest.version ?? "",
                                      reviewed: [:], selected: [], enabled: false, removed: true)
        saveActivationChoice(choice)
    }

    mutating func recordBindingChoice(_ id: UUID) throws {
        guard let workspaceID, let binding = bindings?.first(where: { $0.id == id }),
              let package = installed?[binding.component], let installation = package.installation else { return }
        let signatures = try ActivationChoice.signatures(package.definition(binding), package: package)
        let selected = Set(components.settings[id]?["operations"]?.strings ?? []).intersection(signatures.keys)
        let choice = ActivationChoice(workspace: workspaceID, installation: installation, area: binding.area,
                                      kind: binding.kind, entry: binding.entry, binding: id,
                                      version: package.manifest.version, reviewed: signatures,
                                      selected: selected, enabled: binding.enabled, removed: false,
                                      disabledGeneration: binding.enabled ? nil : binding.generation)
        saveActivationChoice(choice)
    }

    /// Only called with the server-recomputed plan inside the commit. Preserve
    /// the user's explicit choices even for a not-yet-connected source. Do not
    /// interpret an inability to run today as a new refusal or a new consent.
    mutating func recordActivation(_ request: CJ, preview: CJ) throws {
        let installation = try request.identifier("installation")
        let area = try request.identifier("area")
        guard let workspaceID, let package = installed?[installation.uuidString] else { throw ComponentAdapterError.denied }
        for row in preview["entries"]?.list ?? [] {
            guard let kind = EntryKind(rawValue: try row.field("kind")) else { throw ComponentAdapterError.denied }
            let entry = try row.field("entry")
            let key = kind.rawValue + ":" + entry
            let explicit = request["intent"]?["enabled"]?[key] != nil ||
                (kind == .connector && request["intent"]?["operations"]?[entry] != nil)
            let ready = row["status"] == .string("ready")
            let waiting = row["status"] == .string("needsChoice") || row["status"] == .string("unavailable")
            let pending = waiting && row["binding"] == nil && row["reason"] != .string("binding") &&
                (explicit || row["history"] == .string("first"))
            let disabled = explicit && (row["shouldDisable"] == .bool(true) ||
                (row["status"] == .string("disabled") && row["binding"] == nil))
            guard ready || pending || disabled else { continue }
            let candidates = (bindings ?? []).filter {
                $0.area == area && $0.component == installation.uuidString && $0.kind == kind && $0.entry == entry
            }
            let current = candidates.first { $0.id == row["binding"]?.uuid } ?? (candidates.count == 1 ? candidates.first : nil)
            guard candidates.isEmpty || current != nil else { throw ComponentAdapterError.conflict }
            if ready, current == nil { throw ComponentAdapterError.conflict }
            if !explicit, row["unchanged"] == .bool(true) { continue }
            let descriptor = package.manifest.entries.first { $0.0 == kind && $0.1.id == entry }
            let definition = descriptor.flatMap { package.definitions?[$0.1.entry] }
            let signatures = try ActivationChoice.signatures(definition, package: package)
            let choice = ActivationChoice(workspace: workspaceID, installation: installation, area: area,
                                          kind: kind, entry: entry, binding: current?.id, version: package.manifest.version,
                                          reviewed: signatures, selected: Set(row["selected"]?.strings ?? []).intersection(signatures.keys),
                                          enabled: !disabled, removed: false,
                                          disabledGeneration: disabled ? current?.generation : nil,
                                          suspendedSelection: disabled && row["selected"]?.list.isEmpty == false ? true : nil)
            saveActivationChoice(choice)
        }
    }
}
