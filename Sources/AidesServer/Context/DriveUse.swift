import AidesCore
import Foundation

/// A Drive API grant belongs to the human View. Only the separately
/// authorized MCP connector may supply a reviewed, local, private turn.
enum DriveUse {
    static let agent = "googledriveagent"
    static let view = "googledrive"

    static func saveJournal(_ items: [CJ]) -> CJ {
        .object(["items":.array(items.map { item in
            .object(["index":item["index"] ?? .null, "status":item["status"] ?? .null])
        })])
    }

    static func matches(_ execution: CJ, account: CJ? = nil) -> Bool {
        let profiles: [CJ] = [.string(agent), .string(view)]
        if profiles.contains(execution["profile"]?["id"] ?? .null) ||
            profiles.contains(account?["entry"] ?? .null) ||
            profiles.contains(account?["declaration"] ?? .null) { return true }
        for value in [account?["origin"], account?["endpoint"], execution["url"]] {
            guard let address = value?.stringValue, let url = URLComponents(string:address),
                  let host = url.host?.trimmingCharacters(in:CharacterSet(charactersIn:".")).lowercased() else { continue }
            if ["drive.googleapis.com","drivemcp.googleapis.com","drive.google.com"].contains(host) ||
                (host == "www.googleapis.com" && url.path.lowercased().split(separator:"/").contains("drive")) {
                return true
            }
        }
        return false
    }

    /// The View also has two local, read-only host file operations for
    /// choosing a file to upload. Neither may request a service connection.
    static func allowsRoute(_ op: CJ, entry: String, caller: String, automatic: Bool) -> Bool {
        let expected = caller == "view" ? view : agent
        guard ["view","agent"].contains(caller), entry == expected,
              let execution = op["execution"], execution["adapter"] == .string("host"),
              op["availability"] == .array([.string(caller)]), let name = op["id"]?.stringValue else { return false }
        if execution["capability"] == .string("file") {
            return caller == "view" && op["connection"] == nil && execution["profile"] == nil &&
                ["list","read"].contains(name) && execution["action"] == .string(name) &&
                op["effects"] == .array([.string("read")])
        }
        return execution["profile"]?["id"] == .string(expected) && execution["capability"] == .string("service") &&
            op["connection"] == .string(expected) && (!automatic || (caller == "view" && ["browse","details"].contains(name)))
    }

    static func permits(_ op: CJ, account: CJ?, basis: TaskBasis?, explicit: Bool) -> Bool {
        guard explicit, let account, let principal = try? HostAccount.decode(account), !principal.expired,
              principal.method == "oauth", principal.origin == "https://drivemcp.googleapis.com",
              principal.endpoint == nil, !principal.privateNetwork, principal.entry == agent,
              principal.declaration == agent, op["connection"] == .string(agent),
              let execution = op["execution"], execution["adapter"] == .string("host"),
              execution["version"] == .int(1), execution["capability"] == .string("service"),
              execution["profile"]?["id"] == .string(agent), execution["action"] == .string("read"),
              op["availability"] == .array([.string("agent")]), op["effects"] == .array([.string("read"),.string("outbound")]),
              let name = op["id"]?.stringValue, ["find","details","extract"].contains(name),
              principal.scopes.isSuperset(of:["drive.list","drive.agent","drive.local"]),
              principal.scopes.isSubset(of:["drive.list","drive.agent","drive.local","drive.read"]),
              name != "extract" || principal.scopes.contains("drive.read") else { return false }
        // A nil basis is for the source chooser only. Disallow forwarding
        // via a custom endpoint, cloud reviewer, or alternative connection.
        guard let basis else { return true }
        return basis.agentVersion == 1 && [.mlx,.mock].contains(basis.target.provider) &&
            basis.target.connection == nil && basis.method == nil && basis.reviewer == nil
    }

    static func authorize(_ request: HostRequest, account: HostAccount, row: CJ) throws {
        guard request.profile == account.entry, request.profile == account.declaration,
              request.operation["execution"] == request.execution, request.binding.entry == request.profile,
              request.conditional == nil else { throw ComponentAdapterError.denied }
        if request.profile == view {
            guard request.caller == "view", request.mailBasis == nil, request.localModel == nil,
                  account.origin == "https://www.googleapis.com", account.method == "oauth",
                  account.endpoint == nil, !account.privateNetwork else { throw ComponentAdapterError.denied }
            return
        }
        guard request.caller == "agent", request.localModel == true, request.selector == nil,
              let basis = request.mailBasis, permits(request.operation,account:row,basis:basis,
                  explicit:basis.selectedConnectors?.contains(request.binding.id) == true)
        else { throw ComponentAdapterError.denied }
    }

    /// Only task-scoped UUIDs, short screened titles and one requested
    /// excerpt are model data. Do not forward diagnostics, raw IDs or URLs.
    static func project(_ result: CJ, operation: String, input: CJ) throws -> CJ {
        let denied = ComponentAdapterError.denied
        guard ["find","details","extract"].contains(operation),
              let status = result["status"]?.stringValue,
              ["ok","partial","empty","unavailable","restricted","rateLimited"].contains(status) else { throw denied }
        var data = ["status":CJ.string(status)]
        guard ["ok","partial"].contains(status) else { return .object(data) }
        guard let items = result["items"]?.arrayValue, items.count <= (operation == "find" ? 5 : 1) else { throw denied }
        func token(_ field: CJ?) throws -> CJ {
            guard let id = field?.uuid, field == .id(id) else { throw denied }
            return .id(id)
        }
        data["items"] = .array(try items.map { item -> CJ in
            guard let title = item["title"]?.stringValue, title.utf8.count <= 512,
                  let type = item["type"]?.stringValue, ["file","folder"].contains(type) else { throw denied }
            var fields: [String:CJ] = ["title":.string(try ContentUse.screen(title)),"type":.string(type)]
            for name in ["id","version"] {
                let value = try token(item[name])
                guard operation == "find" || value == input[name] else { throw denied }
                if operation != "extract" { fields[name] = value }
            }
            if operation == "extract" {
                guard type == "file", let text = item["text"]?.stringValue, text.utf8.count <= 4096 else { throw denied }
                fields["text"] = .string(try ContentUse.screen(text))
            }
            return .object(fields)
        })
        if operation == "find", let next = result["next"] { data["next"] = try token(next) }
        let value = CJ.object(data)
        guard try JSONEncoder.sortedComponent(value).count <= 8192 else { throw ComponentAdapterError.limit }
        return value
    }
}

/// Exists only in a single MailTurn, never encoded. No model-supplied
/// text can leave the process after an MCP result, even to the same service.
struct DriveTurn: Sendable {
    private var query: String?
    private var next: UUID?
    private var finished = false

    // The deadline is fixed before the first access. Pagination, approvals
    // and retries cannot extend it. Capture no user data in the cleanup task.
    static func scheduleExpiry(_ task: UUID, store: StateStore<ServerState>) {
        Task { [weak store] in
            guard let deadline = await store?.snapshot().context.mail[task]?.deadline else { return }
            do { try await Task.sleep(until:deadline,clock:.continuous) } catch { return }
            while let store, await store.snapshot().context.mail[task]?.deadline == deadline {
                do {
                    try await store.update { $0.expireDriveTurn(task,deadline:deadline) }
                    return
                } catch {
                    do { try await Task.sleep(for:.seconds(30)) } catch { return }
                }
            }
        }
    }

    func permits(_ operation: String, input: CJ, evidence: [UUID:CJ]) -> Bool {
        guard !finished, let fields = input.objectValue else { return false }
        if operation == "find" {
            guard let text = input["query"]?.stringValue, (1...255).contains(text.count), text.utf8.count <= 1020,
                  text.trimmingCharacters(in:.whitespacesAndNewlines) == text,
                  (try? ContentUse.screen(text)) != nil else { return false }
            if let query {
                return query.utf8.elementsEqual(text.utf8) && Set(fields.keys) == ["query","cursor"] &&
                    next != nil && next.map(CJ.id) == input["cursor"]
            }
            return evidence.isEmpty && Set(fields.keys) == ["query"]
        }
        guard ["details","extract"].contains(operation), Set(fields.keys) == ["id","version"],
              input["id"]?.uuid != nil, input["version"]?.uuid != nil else { return false }
        return evidence.values.contains { value in
            value["items"]?.list.contains {
                $0["id"] == input["id"] && $0["version"] == input["version"] &&
                    (operation != "extract" || $0["type"] == .string("file"))
            } == true
        }
    }

    mutating func accept(_ operation: String, input: CJ, result: CJ) {
        if operation == "find" {
            query = input["query"]?.stringValue
            next = result["next"]?.uuid
        }
        if operation == "extract" || !["ok","partial"].contains(result["status"]?.stringValue) {
            finished = true
            query = nil
            next = nil
        }
    }
}

extension ServerState {
    mutating func expireDriveTurn(_ task: UUID, deadline: ContinuousClock.Instant) {
        guard let turn = context.mail[task], turn.driveUse != nil, turn.deadline == deadline,
              turn.deadline <= .now || turn.expires <= .now else { return }
        context.mail[task] = nil
        if let index = runs.firstIndex(where:{ $0.id == task && !$0.status.isTerminal }) {
            transitionRun(at:index,to:.cancelled)
            runs[index].updatedAt = .now
            runs[index].error = "Private review expired. Start a new request."
            discardChatAttachments(for:task)
        }
        revise()
    }
}
