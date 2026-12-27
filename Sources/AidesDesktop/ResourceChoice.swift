import AidesCore
import Foundation

/// The UI can request a scoped reference. Only the Mac hosting the resource
/// can stage a new path, which never appears in a network request.
struct ResourceScope: Equatable {
    let target: UUID
    let fields: ComponentJSON

    var purpose: String { fields.text("purpose") }
    var folder: Bool { !["source","output","projectEdit"].contains(purpose) || fields.flag("folder") }

    init(target: UUID, project: UUID, area: UUID, binding: UUID, run: UUID, folder: Bool) {
        self.target = target
        fields = .object([
            "purpose": .string("projectEdit"), "target": .string(target.uuidString), "area": .string(area.uuidString),
            "project": .string(project.uuidString), "binding": .string(binding.uuidString),
            "run": .string(run.uuidString), "folder": .bool(folder)
        ])
    }

    init(target: UUID, project: UUID, area: UUID, previous: UUID?, access: ProjectEditAccess) {
        self.target = target
        fields = ComponentJSON.object([
            "purpose": .string("projectEditFolder"), "target": .string(target.uuidString),
            "area": .string(area.uuidString), "project": .string(project.uuidString),
            "access": (try? ComponentJSON.encoding(access)) ?? .null
        ]).updating("previous", previous.map { .string($0.uuidString) })
    }

    init(target: UUID, project: UUID, area: UUID, previous: UUID?, platform: ProjectPlatform, canReport: Bool) {
        self.target = target
        fields = ComponentJSON.object([
            "purpose": .string("project"), "target": .string(target.uuidString), "area": .string(area.uuidString),
            "project": .string(project.uuidString), "platform": .string(platform.rawValue), "canReport": .bool(canReport)
        ]).updating("previous", previous.map { .string($0.uuidString) })
    }

    init(target: UUID, binding: ComponentJSON, purpose: String = "directory", folder: Bool = true,
         actions: Set<String> = [], metric: ComponentCellMetric? = nil) {
        self.target = target
        var payload: [String: ComponentJSON] = ["target": .string(target.uuidString), "purpose": .string(purpose)]
        for key in ["area", "installation", "entry", "version", "connection"] { payload[key] = binding[key] }
        payload["binding"] = binding["id"]
        if !binding.items("projects").isEmpty { payload["projects"] = binding["projects"] }
        if ["source","output"].contains(purpose) {
            payload["resource"] = binding.items("resources").first
            payload["folder"] = .bool(folder)
            payload["actions"] = .array(actions.sorted().map(ComponentJSON.string))
            if let metric {
                payload["sheet"] = .string(metric.sheet)
                payload["cell"] = .string(metric.cell)
            }
        }
        fields = .object(payload)
    }

    func request(_ operation: String, reuse: UUID? = nil) -> ComponentJSON {
        fields.updating("op", .string(operation)).updating("reuse", reuse.map { .string($0.uuidString) })
    }

    func check(_ response: ComponentJSON, requester: UUID, expected: UUID? = nil) throws -> UUID {
        guard let id = UUID(uuidString: response.fieldID), expected == nil || expected == id,
              UUID(uuidString: response.text("requester")) == requester,
              response["path"] == nil else { throw ServerError.invalidResponse }
        for key in ["target","purpose","area","project","previous","platform","canReport",
                    "installation","entry","binding","version","connection","resource","sheet","cell","run","access"] {
            guard fields[key] == response[key] else { throw ServerError.invalidResponse }
        }
        if purpose == "projectEditFolder" {
            guard response["reuse"] == nil, response["folder"] == nil,
                  (try? ProjectEditAccess.selection(response["access"])) != nil else { throw ServerError.invalidResponse }
        }
        guard (!["source","output","projectEdit"].contains(purpose) || fields["folder"] == response["folder"]),
              ["actions","projects"].allSatisfy({ fields.strings($0).sorted() == response.strings($0).sorted() })
        else { throw ServerError.invalidResponse }
        return id
    }
}

struct ReadyResource: Equatable {
    let id: UUID
    let requester: UUID
    let scope: ResourceScope
    let name: String

    init(_ response: ComponentJSON, scope: ResourceScope, requester: UUID, expected: UUID? = nil) throws {
        id = try scope.check(response, requester: requester, expected: expected)
        let metric = scope.fields.strings("actions") == ["metric"]
        guard response.text("status") == "ready", metric ? response["name"] == nil : FileAction.leaf(response.text("name"))
        else { throw ServerError.invalidResponse }
        name = metric ? L10n.text("One cell is authorized.") : response.text("name")
        self.requester = requester
        self.scope = scope
    }
}

struct ResourceOption: Identifiable {
    let id: UUID
    let name: String
    init?(_ row: ComponentJSON, folder: Bool, metric: Bool = false) {
        guard let id = UUID(uuidString: row.text("reuse")), row["folder"] == .bool(folder),
              metric ? row.text("name").isEmpty : FileAction.leaf(row.text("name")) else { return nil }
        self.id = id
        name = metric ? L10n.text("One numeric cell") : row.fieldName
    }
}

struct ResourcePrompt: Identifiable {
    let id: UUID
    let requester: UUID
    let target: UUID
    let row: ComponentJSON
    var folder: Bool { ["project","projectEditFolder","directory"].contains(row.text("purpose")) || row.flag("folder") }
    var metric: Bool { row.strings("actions") == ["metric"] }

    init?(_ row: ComponentJSON, host: UUID) {
        guard let id = UUID(uuidString: row.fieldID), row.text("status") == "pending",
              let requester = UUID(uuidString: row.text("requester")),
              UUID(uuidString: row.text("target")) == host, UUID(uuidString: row.text("area")) != nil,
              ["project","directory","source","output","projectEdit","projectEditFolder"].contains(row.text("purpose")),
              row["path"] == nil else { return nil }
        if row.text("purpose") == "projectEditFolder" {
            guard UUID(uuidString: row.text("project")) != nil, row["reuse"] == nil, row["folder"] == nil,
                  row["previous"] == nil || UUID(uuidString: row.text("previous")) != nil,
                  (try? ProjectEditAccess.selection(row["access"])) != nil else { return nil }
        } else if row.text("purpose") == "projectEdit" {
            guard ["project", "binding", "run"].allSatisfy({ UUID(uuidString: row.text($0)) != nil }),
                  row["folder"]?.boolValue != nil, row["reuse"] == nil else { return nil }
        }
        self.id = id
        self.requester = requester
        target = host
        self.row = row
    }

    func stage(_ url: URL, ticket: UUID, root: URL) throws -> URL {
        guard url.isFileURL else { throw ServerError.invalidResponse }
        try LocalImport.makeDirectory(root)
        let file = root.appending(path: ticket.uuidString + ".directory")
        var selection = ["path": url.path, "request": id.uuidString]
        if ["projectEdit", "projectEditFolder"].contains(row.text("purpose")) {
            // Pin on the resource Mac while the picker result is current.
            // A replacement before the host receives the ticket is stale.
            let pin = try ComponentFilePin.choose(url, directory: folder)
            selection["parent"] = pin.identity
            selection["version"] = pin.version
            selection["issued"] = String(Date.now.timeIntervalSince1970)
        }
        let data = try JSONEncoder().encode(selection)
        try data.write(to: file, options: .withoutOverwriting)
        return file
    }
}

extension Workspace {
    func resourceChoice(_ request: ComponentJSON, session: ChatSession, target: UUID) async throws -> ComponentJSON {
        guard session == ChatSession(self), files.board.host == target, !isPreview else { throw CancellationError() }
        let client = try authenticated()
        guard client.credential?.deviceID == session.device,
              isLocalMode ? client.endpoint.isLoopback : client.endpoint.url.scheme == "https" && !client.endpoint.isLoopback
        else { throw ServerError.insecureAddress }
        let reply: ComponentJSON = try await client.post(["resource-choices"], body: request)
        guard session == ChatSession(self), files.board.host == target else { throw CancellationError() }
        return reply
    }
}
