import AidesCore
import Foundation

/// A reviewed license is host authority, not form input. The account pin
/// covers the workspace, installation, account and credential generation.
/// New keys and different workspaces require their own metering review.
struct AeroLicense: Sendable {
    enum Tier: Sendable { case personal, standard, premium }
    enum Use: Sendable { case personalOrAcademic, business, businessToBusiness }
    let tier: Tier
    let use: Use
    let accountPin: String
    let billingReviewed: Bool
    let displayRights: Bool
    let expires: Date

    func active(at now: Date) -> Bool {
        guard billingReviewed, displayRights, expires > now,
              accountPin.wholeMatch(of: /[0-9a-f]{64}/) != nil else { return false }
        switch use {
        case .personalOrAcademic: return true
        case .business: return tier != .personal
        case .businessToBusiness: return tier == .premium
        }
    }

    static func pin(_ account: HostAccount) throws -> String {
        try TaskBasis.fingerprint([account.workspace.uuidString, account.installation.uuidString,
                                   account.id.uuidString, account.generation.uuidString])
    }
}

enum EcoN15b: ServiceAdapter {
    static let origin = "https://aeroapi.flightaware.com"
    static let status = ServiceRoute(
        profile: "aeroapi", operation: "status", action: "read", origin: origin,
        endpoint: .official(origin + "/aeroapi"), methods: ["token"], scopes: ["flights.read"],
        callers: ["view"], inputs: AeroFlightQuery.keys, requiresResource: false, uses: [.display]
    )
    // Distribution approval allows key registration for a reviewed deployment.
    // Billing is separately authorized per connection after the key is bound.
    // Neither decision can be supplied by a package, user form or API response.
    struct Deployment: Sendable {
        let packageDigest: String
        let expires: Date
        let licenses: [AeroLicense]

        func current(at now: Date) -> Bool {
            expires > now && packageDigest.wholeMatch(of: /[0-9a-f]{64}/) != nil
        }
    }

    private static let reviewed: Deployment? = nil
    static var routes: [ServiceRoute] {
        reviewed?.current(at: .now) == true ? [status] : []
    }

    static func authorize(_ licenses: [AeroLicense], account: HostAccount, receipt: CJ?,
                          binding: UUID, device: UUID, now: Date) throws {
        let pin = try AeroLicense.pin(account)
        guard licenses.contains(where: { $0.accountPin == pin && $0.active(at: now) }),
              account.entry == status.profile, account.declaration == status.profile,
              account.method == "token", account.scopes == status.scopes, !account.expired,
              account.origin == origin, account.endpoint == nil, !account.privateNetwork,
              receipt?["source"] == .string("view"), receipt?["serviceView"] == .bool(true),
              receipt?["status"] == .string("dispatching"), receipt?["operation"] == .string(status.operation),
              receipt?["device"]?.uuid == device, receipt?["binding"]?.uuid == binding,
              receipt?["approver"]?.uuid != nil, receipt?["chatGesture"] == nil
        else { throw ComponentAdapterError.denied }
    }

    static func execute(_ session: ServiceSession) async throws -> CJ {
        let request = session.request
        let account = try session.principal()
        guard request.caller == "view", request.localModel == nil, request.selector == nil,
              request.profile == status.profile, request.binding.entry == status.profile,
              request.operation["id"] == .string(status.operation),
              request.settings["connection"]?.uuid == account.id,
              request.purposeGrant?.allowed == [.display] else { throw ComponentAdapterError.denied }

        // An automatic read can otherwise have exactly the same input and
        // caller as a user gesture. Require its single-use gateway receipt.
        func check() async throws {
            try await session.check()
            let state = await request.store.snapshot()
            let now = Date.now
            guard let reviewed, reviewed.current(at: now),
                  let package = state.installed?[request.binding.component],
                  package.digest == reviewed.packageDigest, package.manifest.id == "travel",
                  let receipt = state.components.receipts[request.id], let pageID = receipt["page"]?.uuid,
                  let page = try? state.activeBinding(pageID), page.entry == "aeroapi", page.kind == .view,
                  page.component == request.binding.component,
                  let view = package.definition(page), view["dataSources"]?.arrayValue?.isEmpty == true,
                  view["actions"]?.arrayValue?.map({ $0["operation"] }) == [.string(status.operation)]
            else { throw ComponentAdapterError.denied }
            try authorize(reviewed.licenses, account: account, receipt: receipt, binding: request.binding.id,
                          device: request.device, now: now)
        }

        try await check()
        let query = try AeroFlightQuery(request.input)
        let output = try await query.lookup(now: .now) { path, parameters in
            try await check()
            return try await session.send(.get, path: path, query: parameters,
                                          headers: ["Accept": "application/json"], limit: AeroFlightQuery.byteLimit)
        }
        try await check()
        return output
    }
}
