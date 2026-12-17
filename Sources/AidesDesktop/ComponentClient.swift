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
    @ObservationIgnored private var expiryTask: Task<Void, Never>?
    private let transport: @MainActor (Payload) async throws -> ComponentJSON

    init(area: UUID?, project: UUID? = nil,
         transport: @escaping @MainActor (Payload) async throws -> ComponentJSON) {
        self.area = area
        self.project = project
        self.transport = transport
    }

    convenience init(workspace: Workspace, area: UUID?, project: UUID? = nil) {
        let reset = workspace.workspaceResetRevision
        self.init(area: area, project: project) { payload in
            // A settings window can exist before the initial pair has finished.
            guard workspace.isConnected, let device = workspace.deviceID,
                  workspace.workspaceResetRevision == reset else { throw CancellationError() }
            let result: ComponentJSON = try await workspace.authenticated().post(["components","manage"], body: payload)
            guard workspace.isConnected, workspace.deviceID == device, workspace.workspaceResetRevision == reset else { throw CancellationError() }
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

    /// Expiry needs to remove visible values even if the workspace is otherwise idle.
    /// The server independently checks its own clock at each use.
    private func watchExpiry() {
        expiryTask?.cancel()
        let earliest = bindings.filter { $0.flag("enabled") }.compactMap { $0["expires"]?.intValue }.min()
        guard let earliest else { return }
        let start = epoch
        let delay = min(86_400, Double(earliest) - Date.now.timeIntervalSince1970)
        if delay <= 0 {
            invalidate()
            message = L10n.text("Access expired. Reload the page.")
            return
        }
        expiryTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            guard let self, self.epoch == start else { return }
            if delay >= 86_400 && Date.now.timeIntervalSince1970 < Double(earliest) {
                self.watchExpiry()
                return
            }
            self.expiryTask = nil
            self.invalidate()
            await self.refresh(force: true)
        }
    }

    func invalidate() {
        expiryTask?.cancel()
        expiryTask = nil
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
            watchExpiry()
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
        guard !pagePresentation(binding).needsReview else { throw ComponentPagePresentation.ReviewRequired() }
        var body = fields
        body["binding"] = id
        body["version"] = version
        body["area"] = .string(area.uuidString)
        return try await request(action, body)
    }
}

struct ComponentPagePresentation {
    let label: String
    let needsReview: Bool

    struct ReviewRequired: LocalizedError {
        var errorDescription: String? {
            L10n.text("The connector changed. Open Area Settings, check the connection, then edit and save this view or widget again.")
        }
    }
}

extension ComponentClient {
    /// Never label a frozen page with the account or dataset of a newer grant.
    func pagePresentation(_ page: ComponentJSON) -> ComponentPagePresentation {
        let package = installations.first { $0.fieldID == page.text("installation") }
        let entry = package?["manifest"]?.items(page.text("kind") + "s").first { $0.fieldID == page.text("entry") }
        func display(_ details: [String] = [], review: Bool = false) -> ComponentPagePresentation {
            let names = [page.fieldName] + details + [package?.sourceLabel].compactMap { $0 }
            return ComponentPagePresentation(label: names.joined(separator: " · "), needsReview: review)
        }
        guard let id = page["connector"]?.stringValue else {
            return display(review: entry?.strings("requires").contains { $0.hasPrefix("connector:") } == true)
        }
        guard let connector = bindings.first(where: { $0.fieldID == id }),
              connector.flag("enabled"), connector.text("kind") == "connector",
              connector.text("area") == page.text("area"), connector.items("projects").isEmpty,
              connector["installation"] == page["installation"],
              let version = page["connectorVersion"]?.intValue, connector["version"]?.intValue == version else {
            return display(review: true)
        }
        var details = [String]()
        if let account = connector["connection"]?.stringValue {
            guard let connection = connections.first(where: {
                $0.fieldID == account && $0["installation"] == connector["installation"] && $0["entry"] == connector["entry"]
            }) else { return display(review: true) }
            details.append(connection.fieldName)
        }
        if let resource = page["configuration"]?["resource"]?.stringValue {
            guard connector.strings("resources").contains(resource) else { return display(review: true) }
            details.append(resource)
        }
        if let id = connector["dataset"]?.stringValue {
            guard let dataset = datasets.first(where: { $0.fieldID == id }) else { return display(review: true) }
            details.append(dataset.fieldName + " · " + String(id.prefix(8)))
        }
        details.append(connector.fieldName + " · " + String(id.prefix(8)))
        return display(details)
    }
}
