import AidesCore
import Foundation
import Synchronization

/// The only running-tool channel to an enrolled resource Mac. The user
/// message, model request, attempt token and workspace paths stay on the host.
struct RemoteProjectTool: Sendable {
    let gateway: OperationGateway
    let store: StateStore<ServerState>
    let claim: ClaimedReply
    let model: ModelProfile
    let grant: ProjectEditGrant
    let intent: ProjectEditIntent

    private func validate(_ state: ServerState) throws {
        let scope = try gateway.toolScope(claim, model, state)
        guard grant.remoteSelection != nil, scope.grant == grant, scope.intent == intent else { throw ProjectIO.changed }
    }

    private func send<Value: Decodable>(_ command: RemoteDiskCommand) async throws -> Value {
        let bytes = try await gateway.sendRemoteEdit(grant: grant, device: intent.device, store: store,
                                                     payload: AppJSON.encoder().encode(command)) { state, item, seal in
            try validate(state)
            // Listing, reading, preparing, and checking a prior operation
            // can never request even a single write permit.
            guard item == nil, seal == nil else { throw ProjectIO.changed }
        }
        return try AppJSON.decoder().decode(Value.self, from: bytes)
    }

    func list(_ directory: String) async throws -> [String] {
        guard intent.needsDiscovery, model.kind.isLocal,
              directory.isEmpty || (intent.includes(directory + "/") && grant.binding.access.recursive &&
                                     grant.binding.access.includes(directory)) else { throw ProjectIO.changed }
        let names: [String] = try await send(.list(intent, directory))
        let prefix = directory.isEmpty ? "" : directory + "/"
        guard names.count <= 10_000 else { throw ProjectIO.changed }
        return try names.filter { name in
            guard intent.includes(name) else { return false }
            let file = name.hasSuffix("/") ? String(name.dropLast()) : name
            guard file.utf8.starts(with: prefix.utf8), !file.dropFirst(prefix.count).contains("/"),
                  grant.binding.access.includes(file) else { throw ProjectIO.changed }
            return true
        }
    }

    func read(_ path: String, vacant: Bool, reference: String) async throws -> ProjectToolOffer.File {
        guard intent.includes(path), grant.binding.access.includes(path),
              ProjectEditRiskPolicy.target(path) != .blocked else { throw ProjectIO.changed }
        let file: RemoteDiskFile = try await send(.read(intent, path, vacant))
        guard file.path.utf8.elementsEqual(path.utf8), vacant == (file.original == nil),
              file.original.map({ ProjectEditRiskPolicy.content($0) != .blocked }) ?? true else { throw ProjectIO.changed }
        let target = ProjectToolTarget.remote(try ProjectRelativePath(path), grant: grant, seal: file.seal, original: file.original)
        try target.validate(grant: grant)
        return .init(reference: reference, target: target, original: file.original)
    }
}
