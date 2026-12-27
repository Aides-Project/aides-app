import AidesCore
import Foundation

/// Only the native Area binding form asks for one selected connection. Never
/// add subject, instance or selector to a shared catalog or account directory.
struct MastodonBindingChoice {
    let area: UUID
    let connection: UUID
    let installation: UUID
    let workspace: UUID
    let revision: Int

    init(_ request: CJ) throws {
        let fields = "action workspaceID revision area connection installation mastodonChoice hostCapabilities"
        guard (try? request.fields(fields,"mastodonChoice")) != nil, request["action"] == .string("catalog"),
              request["mastodonChoice"] == .string("display"),
              let workspace = request["workspaceID"]?.uuid, let area = request["area"]?.uuid,
              let revision = request["revision"]?.intValue, let connection = request["connection"]?.uuid,
              let installation = request["installation"]?.uuid else { throw ComponentAdapterError.denied }
        self.area = area
        self.connection = connection
        self.installation = installation
        self.workspace = workspace
        self.revision = revision
    }

    func projection(account: HostAccount, permitted: [String]) throws -> CJ {
        guard account.id == connection, account.workspace == workspace, account.installation == installation,
              !account.expired, !permitted.isEmpty, let site = try? GroupMastodonOAuth.site(account),
              GroupMastodonOAuth.validSubject(account.subject, host: site.host)
        else { throw ComponentAdapterError.denied }
        let id = account.subject.dropFirst(site.host.count + 1)
        return .object(["workspaceID": .id(workspace), "revision": .int(revision), "area": .id(area),
                        "connection": .id(connection), "installation": .id(installation),
                        "resource": .string("mastodon." + site.host + "." + id)])
    }
}

extension ServerState {
    func mastodonBindingChoice(_ request: CJ, device: UUID?) throws -> CJ {
        let choice = try MastodonBindingChoice(request)
        // The setup sheet can be open before the user joins the Area. It is
        // still tied to an existing, enabled Area and a verified installation.
        guard let device, choice.workspace == workspaceID, choice.revision == (contextRevision ?? 0),
              componentsEnabled(choice.area), !componentPaused(choice.installation.uuidString, in: choice.area),
              let package = installed?[choice.installation.uuidString],
              request["hostCapabilities"]?[HostCapability.serviceGroups]?.intValue == HostCapability.version,
              HostCapability.accepts(package.hostRequirements, advertised:request["hostCapabilities"]),
              let live = components.connections[choice.connection],
              let account = try? HostAccount.decode(live), account.entry == "mastodon"
        else { throw ComponentAdapterError.denied }
        try requirePairedDevice(device)
        try requireArea(choice.area)
        try requireActiveConnection(choice.connection)
        try account.validateOwner(in: self)
        try account.validateAuthorization(in: self)
        // validateAuthorization verifies the official installation, service
        // origin and current permissions. Require at least one usable action.
        let permitted = account.catalogProjection(in: self)["serviceOperations"]?.strings ?? []
        return try choice.projection(account:account, permitted:permitted)
    }
}
