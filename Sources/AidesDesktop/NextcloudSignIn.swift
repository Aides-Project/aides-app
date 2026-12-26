import AidesCore
import Foundation

/// The host checks the OCS UID against every member of an existing group.
/// Labels are only for disambiguation and never identify an account.
struct NextcloudSignIn {
    enum Target: Hashable {
        case new, identity(UUID), reconnect(UUID)
    }

    let source: ComponentServiceSource
    let installation: UUID
    let directory: WorkspaceAccountDirectory
    let offered: [String]
    let active: Set<UUID>

    init?(entry: String, item: ComponentJSON, access: ComponentAccountAccess,
          directory: WorkspaceAccountDirectory, connections: [ComponentJSON]) {
        guard let source = ComponentServiceSource.source(entry), source.requiresNextcloudLogin,
              item.canJoinArea, item["manifest"]?.fieldID == source.component,
              let installation = UUID(uuidString: item.fieldID), access.pairedCallbacks,
              access.availability == nil || access.availability == "available",
              !access.manualScopes.isEmpty else { return nil }
        let choices = ComponentAccountDraft.declarations(item["connectors"]?[entry])
        guard choices.count == 1, choices.first?.fieldID == entry, choices.first?.text("origin") == source.origin
        else { return nil }
        self.source = source
        self.installation = installation
        self.directory = directory
        self.offered = access.manualScopes
        self.active = Set(connections.compactMap { UUID(uuidString: $0.fieldID) })
    }

    var identities: [WorkspaceAccountSummary] {
        directory.accounts.filter { account in
            !account.paused && account.provider == "Nextcloud" && !account.connections.isEmpty &&
                account.connections.allSatisfy { $0.isNextcloud && $0.custodyUnavailable != true }
        }
    }

    var recoverable: [AccountConnectionSummary] {
        identities.flatMap(\.connections).filter {
            $0.entry == source.id && $0.installation == installation &&
                $0.canReconnectNextcloud && !active.contains($0.id)
        }
    }

    func scopes(_ target: Target) -> [String] {
        switch target {
        case .new: return offered
        case .identity(let id): return identities.contains { $0.id == id } ? offered : []
        case .reconnect(let id):
            guard let old = recoverable.first(where: { $0.id == id }) else { return [] }
            return offered.filter(old.scopes.contains)
        }
    }

    var required: String {
        switch source.id {
        case "caldav": "cal.read"
        case "carddav": "card.read"
        default: "dav.list"
        }
    }

    func fields(target: Target, address: String, privateNetwork: Bool, name: String,
                selected: Set<String>, confirmed: Bool) -> ComponentClient.Payload? {
        guard confirmed, !name.trimmed.isEmpty, name.trimmed.utf8.count <= 160,
              name.trimmed.rangeOfCharacter(from: .controlCharacters) == nil,
              Self.valid(address, privateNetwork: privateNetwork),
              !selected.isEmpty, selected.isSubset(of: scopes(target)),
              selected.contains(required) else { return nil }
        var fields: ComponentClient.Payload = [
            "workspaceID": .string(directory.workspaceID.uuidString), "revision": .number(Double(directory.revision)),
            "installation": .string(installation.uuidString), "entry": .string(source.id),
            "name": .string(name.trimmed), "endpoint": .string(address),
            "privateNetwork": .bool(privateNetwork), "confirmed": .bool(true),
            "scopes": .array(selected.sorted().map(ComponentJSON.string)),
            "hostCapabilities": HostCapability.advertisement
        ]
        switch target {
        case .new: break
        case .identity(let id): fields["identity"] = .string(id.uuidString)
        case .reconnect(let id): fields["reauthorizeConnection"] = .string(id.uuidString)
        }
        return fields
    }

    static func valid(_ address: String, privateNetwork: Bool) -> Bool {
        guard ComponentServiceSource.validInstance(address), let url = URLComponents(string: address),
              let host = url.host?.lowercased(), host.contains(".") || host.contains(":"),
              host != "localhost", !host.hasSuffix(".localhost"), !host.hasSuffix("."),
              privateNetwork || !host.hasSuffix(".local"), !url.path.contains("//"),
              !url.path.lowercased().split(separator: "/").contains("remote.php")
        else { return false }
        return true
    }

    /// Check the exact, user-confirmed deployment again on the initiating Mac.
    /// Never render, persist, or include the one-use address in an error.
    static func browser(_ address: String, endpoint: String) -> URL? {
        guard let grant = address.split(separator: "/").last,
              grant.wholeMatch(of: /[a-zA-Z0-9._~-]{16,512}/) != nil,
              let site = URLComponents(string: endpoint, encodingInvalidCharacters: false),
              let login = URLComponents(string: address, encodingInvalidCharacters: false),
              login.scheme == "https", login.host?.lowercased() == site.host?.lowercased(),
              (login.port ?? 443) == (site.port ?? 443), login.user == nil, login.password == nil,
              login.query == nil, login.fragment == nil else { return nil }
        let prefix = site.percentEncodedPath.hasSuffix("/") ? String(site.percentEncodedPath.dropLast()) : site.percentEncodedPath
        guard ["/login/v2/flow/", "/index.php/login/v2/flow/"].contains(where: {
            login.percentEncodedPath == prefix + $0 + grant
        }) else { return nil }
        return login.url
    }

    enum Failure: Error { case invalid, browser, elapsed, uncertain }

    @MainActor
    static func authorize(_ fields: ComponentClient.Payload, client: ComponentClient,
                          session: ComponentOAuthSession, open: (URL) -> Bool,
                          interval: Duration = .seconds(1), lifetime: Duration = .seconds(1200)) async throws -> UUID {
        guard let workspace = fields["workspaceID"], let revision = fields["revision"],
              let endpoint = fields["endpoint"]?.stringValue, let network = fields["privateNetwork"]?.boolValue,
              valid(endpoint, privateNetwork: network) else { throw Failure.invalid }
        let epoch = client.epoch
        let deadline = ContinuousClock.now + lifetime
        func check() throws {
            try Task.checkCancellation()
            try session.check()
            guard client.epoch == epoch, fields["workspaceID"] == client.catalog?["workspaceID"],
                  fields["revision"]?.intValue == client.revision else { throw CancellationError() }
            guard ContinuousClock.now < deadline else { throw Failure.elapsed }
        }
        try check()
        // Do not lose the handle if the sheet closes while the host is starting.
        let reply = try await Task {
            try session.check()
            return try await session.begin(fields)
        }.value
        guard let flow = reply["flow"], UUID(uuidString: flow.stringValue ?? "") != nil else { throw Failure.invalid }
        do {
            try check()
            guard let url = browser(reply.text("login"), endpoint: endpoint),
                  open(url) else { throw Failure.browser }
            while true {
                try await Task.sleep(until: min(.now + interval, deadline), clock: .continuous)
                try check()
                let status = try await client.request("nextcloudPoll", [
                    "workspaceID": workspace, "revision": revision,
                    "hostCapabilities": HostCapability.advertisement, "flow": flow
                ])
                try check()
                if status.text("status") == "waiting", status["connection"] == nil { continue }
                guard status.text("status") == "connected", let id = UUID(uuidString: status.text("connection")),
                      fields["reauthorizeConnection"].map({ $0 == status["connection"] }) ?? true
                else { throw Failure.uncertain }
                return id
            }
        } catch {
            await Task { await session.cancel(flow) }.value
            throw error
        }
    }
}

extension AccountConnectionSummary {
    var isNextcloud: Bool {
        ComponentServiceSource.source(entry)?.requiresNextcloudLogin == true &&
            declaration == entry && method == "appPassword"
    }

    var canReconnectNextcloud: Bool {
        isNextcloud && !paused && !pendingRecovery && custodyUnavailable != true &&
            (status == .disconnected || status == .reauthorizationRequired)
    }
}
