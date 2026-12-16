import AidesCore
import Foundation
import Observation

/// All component data leases are scoped to one verified connection and Area.
/// The existing subscription remains the only workspace long poll.
@MainActor
@Observable
final class ComponentClient {
    typealias Payload = [String: ComponentJSON]
    let area: UUID?
    let project: UUID?
    private(set) var catalog: ComponentJSON?
    private(set) var message: String?
    private(set) var busy = false
    private(set) var epoch = UUID()
    private var refreshID = UUID()
    private let transport: (Payload) async throws -> ComponentJSON

    init(area: UUID?, project: UUID? = nil,
         transport: @escaping (Payload) async throws -> ComponentJSON) {
        self.area = area
        self.project = project
        self.transport = transport
    }

    convenience init(workspace: Workspace, area: UUID?, project: UUID? = nil) {
        let reset = workspace.workspaceResetRevision
        self.init(area: area, project: project) { payload in
            guard workspace.isConnected, workspace.workspaceResetRevision == reset else { throw CancellationError() }
            let result: ComponentJSON = try await workspace.authenticated().post(["components","manage"], body: payload)
            guard workspace.isConnected, workspace.workspaceResetRevision == reset else { throw CancellationError() }
            return result
        }
    }

    var revision: Int? { catalog?["revision"]?.intValue }
    var installations: [ComponentJSON] { catalog?.items("installations") ?? [] }
    var bindings: [ComponentJSON] {
        (catalog?.items("bindings") ?? []).filter { binding in
            guard let area, binding.text("area") == area.uuidString else { return false }
            let projects = binding.strings("projects")
            return project.map { projects.isEmpty || projects.contains($0.uuidString) } ?? true
        }
    }
    var datasets: [ComponentJSON] {
        (catalog?.items("datasets") ?? []).filter { $0.text("area") == area?.uuidString }
    }
    var connections: [ComponentJSON] { catalog?.items("connections") ?? [] }
    var rules: [ComponentJSON] { catalog?.items("rules") ?? [] }
    var documents: [ComponentJSON] { catalog?.items("documents") ?? [] }

    func invalidate() {
        epoch = UUID()
        refreshID = UUID()
        catalog = nil
        message = nil
    }

    func refresh(force: Bool = false) async {
        let id = UUID()
        refreshID = id
        do {
            if !force, let revision {
                let stamp = try await request("revision")
                guard id == refreshID, stamp["revision"]?.intValue != revision else { return }
                // Do not display any pre-revocation data while the new catalog travels.
                catalog = nil
                epoch = UUID()
            }
            var payload = Payload()
            if let area { payload["area"] = .string(area.uuidString) }
            if let project { payload["project"] = .string(project.uuidString) }
            let next = try await request("catalog", payload)
            guard id == refreshID else { return }
            guard let nextRevision = next["revision"]?.intValue, next["installations"]?.arrayValue != nil else {
                throw ServerError.invalidResponse
            }
            if revision != nextRevision { epoch = UUID() }
            catalog = next
            message = nil
        } catch {
            guard id == refreshID, !Task.isCancelled else { return }
            invalidate()
            message = L10n.error(error.localizedDescription)
        }
    }

    func request(_ action: String, _ fields: Payload = [:]) async throws -> ComponentJSON {
        let start = epoch
        try Task.checkCancellation()
        var payload = fields
        payload["action"] = .string(action)
        let value = try await transport(payload)
        try Task.checkCancellation()
        guard start == epoch else { throw CancellationError() }
        return value
    }

    func change(_ action: String, _ fields: Payload, at expected: Int) async throws {
        guard !busy, revision == expected else { throw ServerError.response(status: 409, message: "Reload before saving.") }
        busy = true
        defer { busy = false }
        var payload = fields
        payload["revision"] = .number(Double(expected))
        _ = try await request(action, payload)
        await refresh(force: true)
    }

    func pageRequest(_ action: String, binding: ComponentJSON, fields: Payload = [:]) async throws -> ComponentJSON {
        guard let area, binding.flag("enabled"), bindings.contains(binding),
              let version = binding["version"], let id = binding["id"] else { throw CancellationError() }
        var body = fields
        body["binding"] = id
        body["version"] = version
        body["area"] = .string(area.uuidString)
        return try await request(action, body)
    }
}
