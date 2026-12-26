import AidesCore
import Foundation

/// The page, its connector, installation and account are fixed at the
/// second Contacts review. A display name is never a routing identifier.
struct CardEmailTarget: Sendable {
    enum Purpose: String, Sendable { case draft, invitation }
    let purpose: Purpose
    let pageID: UUID
    let request: UUID
    let recipient: String
    let pin: String

    init(_ claim: CJ, area: UUID, address: String, in state: ServerState) throws {
        guard claim.objectValue?.count == 11, let purpose = Purpose(rawValue: try claim.field("purpose")),
              let id = claim["target"]?.uuid, let request = claim["request"]?.uuid else {
            throw ComponentAdapterError.denied
        }
        let page = try state.activeBinding(id)
        let link = try state.pageConnector(page)
        guard let generation = state.installed?[page.component]?.generation,
              claim["generation"] == .id(generation), claim["version"] == .int(page.version),
              claim["connector"] == .id(link.id), claim["connectorVersion"] == .int(link.version) else {
            throw ComponentAdapterError.denied
        }
        self.purpose = purpose
        self.request = request
        pageID = id
        recipient = try TaskBasis.fingerprint(address)
        pin = try Self.authorize(page, area: area, purpose: purpose, in: state)
    }

    func check(area: UUID, in state: ServerState) throws {
        guard try Self.authorize(state.activeBinding(pageID), area: area, purpose: purpose, in: state) == pin else {
            throw ComponentAdapterError.denied
        }
    }

    private static func authorize(_ page: ComponentBinding, area: UUID, purpose: Purpose,
                                  in state: ServerState) throws -> String {
        let link = try state.pageConnector(page)
        let name = purpose == .draft ? "localdraft" : "create"
        guard page.kind == .view, page.area == area, page.projects.isEmpty, link.projects.isEmpty,
              page.generation != nil, link.generation != nil, let package = state.installed?[page.component],
              let definition = package.definition(link), let settings = state.components.settings[link.id],
              settings["operations"]?.strings.contains(name) == true,
              package.definition(page)?["actions"]?.list.contains(where: {
                  $0["operation"] == .string(name) && (purpose == .invitation || $0["id"] == .string(name))
              }) == true,
              let op = definition["operations"]?.list.first(where: { $0["id"] == .string(name) }),
              OperationEligibility.permits(op, "view") else { throw ComponentAdapterError.denied }
        let grant = try state.pageGrant(page, link)
        switch purpose {
        case .invitation:
            guard package.manifest.id == "calendar",
                  AppleRoute.resolve(op, caller: "view")?.profile == "apple.calendar" else {
                throw ComponentAdapterError.denied
            }
            _ = try AppleHost.selection(op, caller: "view", binding: link, settings: settings, state: state)
            return try TaskBasis.fingerprint([grant, package.appleProvenance(),
                                              String(state.context.resourceHandoffFloor.timeIntervalSince1970)])
        case .draft:
            guard package.manifest.id == "email", let execution = op["execution"],
                  execution["adapter"] == .string("host"), execution["capability"] == .string("service"),
                  execution["action"] == .string("create"), ContentUse.mail(execution),
                  Set(op["effects"]?.strings ?? []) == ["create", "outbound"],
                  op["connection"] == .string(link.entry), execution["profile"]?["id"] == .string(link.entry),
                  let id = settings["connection"]?.uuid, let row = state.components.connections[id] else {
                throw ComponentAdapterError.denied
            }
            try state.checkConnection(row, id: id, operation: op, definition: definition)
            let account = try HostAccount.decode(row)
            guard account.installation.uuidString == link.component, account.entry == link.entry,
                  account.scopes.contains("mail.draft") else { throw ComponentAdapterError.denied }
            return grant
        }
    }
}

extension ServerState {
    /// No Calendar request is dispatched. A paired native client also
    /// verifies the selected Mac's live Calendar availability before display.
    mutating func authorizeContactInvitation(_ payload: CJ, device: UUID,
                                             devices: [AppleDeviceStatus]) throws -> CJ {
        guard let workspaceID, payload["workspaceID"] == .id(workspaceID), payload["project"] == nil,
              let claim = payload["contactInvitation"], claim.objectValue?.count == 2,
              let id = claim["approval"]?.uuid, let offer = context.contactOffers[id],
              offer.delivered, offer.origin == device, let target = offer.target, target.purpose == .invitation,
              claim["request"] == .id(target.request), payload["binding"] == .id(target.pageID),
              payload["area"] == .id(offer.area),
              payload["version"] == .int(try activeBinding(target.pageID).version) else {
            throw ComponentAdapterError.denied
        }
        try offer.check(in: self)
        let link = try pageConnector(activeBinding(target.pageID))
        guard let calendar = components.settings[link.id]?["apple"]?["device"]?.uuid,
              let peer = devices.first(where: { $0.device == calendar }), peer.capabilities.session == .interactive,
              let service = peer.capabilities.services.first(where: { $0.profile == "apple.calendar" }),
              service.operations.contains("create"), service.access == .authorized || service.access == .writeOnly
        else { throw ComponentAdapterError.denied }
        let milliseconds = Int(min(5, offer.expires.timeIntervalSinceNow) * 1000)
        guard milliseconds > 0 else { throw ComponentAdapterError.denied }
        context.contactOffers[id] = nil
        return .object(["contactInvitation": claim, "milliseconds": .int(milliseconds)])
    }
}
