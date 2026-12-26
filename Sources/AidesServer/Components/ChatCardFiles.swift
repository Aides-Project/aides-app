import AidesCore
import Foundation

/// Temporary proof for a file preview. Only use the resolved inputs of this
/// Gateway read, never names or paths from the model to select an original.
struct ChatCardFiles: Sendable, Codable {
    private let scope: HostFileScope
    private let checks: [@Sendable () throws -> Void]

    static func matches(_ execution: CJ) -> Bool {
        guard FilePlanning.supports(execution), execution["capability"] == .string("file"),
              execution["action"] == .string("read") else { return false }
        return ["compare", "plan"].contains(execution["profile"]?["id"]?.text ?? "")
    }

    private static func scope(in state: ServerState, request: ContextRequest,
                              binding: ComponentBinding, resource: String?) throws -> HostFileScope {
        let denied = ComponentAdapterError.denied
        guard request.basis?.target.provider.isLocal == true,
              let workspace = state.workspaceID, let target = state.devices?.host,
              let generation = binding.generation, let package = state.installed?[binding.component],
              let build = package.generation, let settings = state.components.settings[binding.id] else { throw denied }
        let resources = AppleSourceGrant.ordinaryResources(settings)
        guard let selected = resource ?? (resources.count == 1 ? resources.first : nil),
              resources.contains(selected) else { throw denied }
        return HostFileScope(workspace: workspace, installation: binding.component,
            package: build.uuidString + "/" + package.manifest.version + "/" + (package.digest ?? ""),
            area: binding.area, epoch: state.components.areaEpochs?[binding.area],
            binding: binding.id, generation: generation, version: binding.version,
            device: request.deviceID, target: target, resource: selected, caller: "agent")
    }

    init?(state: ServerState, request: ContextRequest, operation: ComponentContextRead,
          input: CJ, result: CJ) async throws {
        guard let execution = operation.fileExecution, Self.matches(execution) else { return nil }
        let denied = ComponentAdapterError.denied
        let key = try Self.scope(in: state, request: request, binding: operation.binding,
                                 resource: input["resource"]?.stringValue)
        var checks = [@Sendable () throws -> Void]()
        func append(_ handle: CJ?, action: String, leaf: CJ?) async throws {
            guard let token = handle?.stringValue, action == "create" || leaf?.stringValue != nil else { throw denied }
            checks.append(try await HostFileVault.shared.chatCheck(token, scope: key, action: action,
                                                                  leaf: leaf?.stringValue))
        }
        if execution["profile"]?["id"] == .string("compare") {
            try await append(input["handle"], action: "read", leaf: result["source"])
            try await append(input["other"], action: "read", leaf: result["otherName"])
        } else {
            guard let action = input["action"]?.stringValue, ["create", "move"].contains(action),
                  let inputs = input["items"]?.arrayValue, let outputs = result["items"]?.arrayValue,
                  (1...32).contains(inputs.count), inputs.count == outputs.count else { throw denied }
            var folders = Set<String>()
            for (index, item) in inputs.enumerated() {
                let row = outputs[index]
                guard row["index"]?.intValue == index, let folder = item["directory"]?.stringValue else { throw denied }
                if folders.insert(folder).inserted {
                    try await append(.string(folder), action: "create", leaf: nil)
                }
                if item["folder"] == .bool(true), item["handle"] == nil, row["source"] == nil { continue }
                // Invalid or denied inputs have no authorized source to show.
                if row["source"] == nil, row["status"] == .string("invalid") || row["status"] == .string("denied") {
                    continue
                }
                try await append(item["handle"], action: action == "create" ? "read" : "move", leaf: row["source"])
            }
        }
        self.scope = key
        self.checks = checks
    }

    func verify(in state: ServerState, request: ContextRequest, binding: ComponentBinding) throws {
        guard scope == (try Self.scope(in: state, request: request, binding: binding, resource: scope.resource))
        else { throw ComponentAdapterError.denied }
        for check in checks { try check() }
    }

    // Expiring records are filtered before persistence. Reject accidental
    // serialization and any attempt to restore a verifier from stored data.
    init(from decoder: Decoder) throws { throw ComponentAdapterError.denied }
    func encode(to encoder: Encoder) throws { throw ComponentAdapterError.denied }
}
