import AidesCore
import Foundation

/// An initial approved read can only request another approved read. Only
/// that second response can authorize one specific draft or local preview.
/// The encrypted locator and row digests stay in the private memory table.
struct CardEmailOffer: Sendable {
    let id: UUID
    let origin: UUID
    let area: UUID
    let expires: Date
    let target: CardEmailTarget?
    var delivered: Bool
    private let approvers: Set<UUID>
    private let display: ServiceDisplayUse
    private let page: UUID
    private let token: String
    private let inputDigest: String
    private let selection: CardEmailSelection

    init(id: UUID, payload: CJ, display: ServiceDisplayUse, result: CJ, in state: ServerState) throws {
        guard let row = state.components.receipts[id], let origin = row["device"]?.uuid,
              let actor = row["approver"]?.uuid, let page = row["page"]?.uuid, let area = row["area"]?.uuid,
              payload["binding"] == .id(page), payload["requestID"] == .id(id),
              payload["source"] == .string("emails"), payload["readOnly"] == .bool(false),
              let input = payload["input"], let token = input["id"]?.stringValue else {
            throw ComponentAdapterError.denied
        }
        self.id = id
        self.origin = origin
        self.page = page
        self.area = area
        self.display = display
        self.token = token
        delivered = actor == origin
        inputDigest = try TaskBasis.fingerprint(input)
        selection = try CardEmailSelection(result: result)
        let limit = min(Date.now.addingTimeInterval(300), display.grant.expiresAt)
        if let claim = payload["contactHandoff"] {
            let (previous, destination) = try Self.destination(payload, device: origin, in: state)
            guard payload["contactGrant"] == .string(destination.pin) else { throw ComponentAdapterError.denied }
            _ = try selection.check(claim)
            target = destination
            expires = min(limit, previous.expires)
            approvers = previous.approvers.union([actor])
        } else {
            target = nil
            expires = limit
            approvers = [actor]
        }
        try check(in: state)
    }

    func check(in state: ServerState, retaining: Bool = false) throws {
        guard expires > .now, let row = state.components.receipts[id],
              row["device"] == .id(origin), row["approver"]?.uuid.map(approvers.contains) == true,
              row["status"] == .string("ok"), row["operation"] == .string("emails"),
              row["serviceView"] == .bool(true), row["source"] == .string("view"),
              row["project"] == nil, row["chatGesture"] == nil, row["page"] == .id(page),
              row["area"] == .id(area), row["binding"] == .id(display.bindingID),
              display.operation["execution"]?["profile"]?["id"] == .string("carddav"),
              display.operation["id"] == .string("emails"), display.valid(in: state) else {
            throw ComponentAdapterError.denied
        }
        try state.requirePairedDevice(origin)
        for actor in approvers { try state.requirePairedDevice(actor) }
        let source = try state.activeBinding(page)
        let binding = try state.pageConnector(source)
        guard source.kind == .view, source.entry == "carddav", source.projects.isEmpty, source.area == area,
              binding.id == display.bindingID, binding.entry == "carddav", binding.projects.isEmpty,
              let package = state.installed?[source.component], package.manifest.id == "contacts",
              package.definition(source)?["actions"]?.list.contains(where: {
                  $0["id"] == .string("emails") && $0["operation"] == .string("emails")
              }) == true, row["pageGrant"] == .string(try state.pageGrant(source, binding)),
              let settings = state.components.settings[binding.id],
              let accountID = settings["connection"]?.uuid, let raw = state.components.connections[accountID],
              let resources = settings["resources"]?.arrayValue, resources.count == 1,
              let book = resources.first?.stringValue else { throw ComponentAdapterError.denied }
        let account = try HostAccount.decode(raw)
        let refs = try GroupX03c.references(account, binding: binding, device: origin, selector: book)
        guard let tag = try refs.resolve("card", token: token).revision, DAVRow.strong(tag) else {
            throw ComponentAdapterError.denied
        }
        if retaining || target?.purpose == .draft {
            guard let grant = try DataPurposePolicy.grant(for: display.operation, binding: binding,
                                                          state: state, resource: book),
                  grant.sources == display.grant.sources, ManualServiceCopy.permitted(grant) else {
                throw ComponentAdapterError.denied
            }
        }
        try target?.check(area: area, in: state)
    }

    static func destination(_ payload: CJ, device: UUID, in state: ServerState) throws -> (Self, CardEmailTarget) {
        guard let claim = payload["contactHandoff"], let previous = claim["approval"]?.uuid,
              let offer = state.context.contactOffers[previous], offer.delivered, offer.origin == device,
              offer.target == nil, let workspace = state.workspaceID, payload["workspaceID"] == .id(workspace),
              payload["action"] == .string("invoke"), payload["operation"] == .string("emails"),
              payload["source"] == .string("emails"), payload["readOnly"] == .bool(false),
              payload["binding"] == .id(offer.page), payload["area"] == .id(offer.area),
              payload["selectionSource"] == nil, payload["project"] == nil, payload["chatGesture"] == nil,
              let input = payload["input"], try TaskBasis.fingerprint(input) == offer.inputDigest,
              let fresh = payload["requestID"]?.uuid, fresh != previous, claim["request"] != .id(fresh)
        else { throw ComponentAdapterError.denied }
        try offer.check(in: state, retaining: claim["purpose"] == .string("draft"))
        let address = try offer.selection.check(claim)
        let target = try CardEmailTarget(claim, area: offer.area, address: address, in: state)
        return (offer, target)
    }

    static func validate(_ payload: CJ, device: UUID, in state: ServerState) throws {
        let (_, target) = try destination(payload, device: device, in: state)
        guard payload["contactGrant"] == .string(target.pin) else { throw ComponentAdapterError.denied }
    }

    static func draftPin(_ proof: CJ, request: CJ, in state: ServerState) throws -> String {
        guard proof.objectValue?.count == 7, let id = proof["cardApproval"]?.uuid,
              let offer = state.context.contactOffers[id], offer.delivered,
              let target = offer.target, target.purpose == .draft,
              let workspace = state.workspaceID, request["workspaceID"] == .id(workspace),
              proof["workspace"] == .id(workspace), proof["page"] == .id(offer.page),
              request["area"] == .id(offer.area), request["binding"] == .id(target.pageID),
              request["requestID"] == .id(target.request), request["project"] == nil,
              request["action"] == .string("invoke"), request["readOnly"] == .bool(false),
              request["operation"] == .string("localdraft"), request["source"] == .string("localdraft"),
              let input = request["input"] else { throw ComponentAdapterError.denied }
        try offer.check(in: state)
        let page = try state.activeBinding(offer.page)
        let binding = try state.pageConnector(page)
        guard let generation = state.installed?[page.component]?.generation,
              proof["generation"] == .id(generation), proof["version"] == .int(page.version),
              proof["connector"] == .id(binding.id), proof["connectorVersion"] == .int(binding.version),
              request["version"] == .int(try state.activeBinding(target.pageID).version) else {
            throw ComponentAdapterError.denied
        }
        try CardEmailSelection.checkDraft(input, recipient: target.recipient)
        return try TaskBasis.fingerprint([offer.origin.uuidString, state.pageGrant(page, binding), target.pin])
    }
}

extension ServerState {
    mutating func offerContactEmail(_ result: CJ, id: UUID, payload: CJ, display: ServiceDisplayUse?) throws {
        guard let display, display.operation["execution"]?["profile"]?["id"] == .string("carddav"),
              display.operation["id"] == .string("emails") else { return }
        context.contactOffers = context.contactOffers.filter { $0.value.expires > .now }
        // An empty list, a weak validator or a full table must not prevent
        // ordinary viewing. An explicitly requested handoff must fail closed.
        if payload["contactHandoff"] != nil {
            guard context.contactOffers.count < 32 else { throw ComponentAdapterError.limit }
            context.contactOffers[id] = try CardEmailOffer(id: id, payload: payload, display: display,
                                                           result: result, in: self)
        } else if context.contactOffers.count < 32 {
            context.contactOffers[id] = try? CardEmailOffer(id: id, payload: payload, display: display,
                                                            result: result, in: self)
        }
    }

    func sealContact(_ payload: CJ, device: UUID) throws -> CJ {
        guard payload["contactGrant"] == nil else { throw ComponentAdapterError.denied }
        guard payload["contactHandoff"] != nil, var fields = payload.objectValue else { return payload }
        let (_, destination) = try CardEmailOffer.destination(payload, device: device, in: self)
        fields["contactGrant"] = .string(destination.pin)
        return .object(fields)
    }

    func contactReview(_ payload: CJ, device: UUID) throws -> String {
        let (_, target) = try CardEmailOffer.destination(payload, device: device, in: self)
        guard let claim = payload["contactHandoff"], let email = claim["value"]?.stringValue,
              let index = claim["index"]?.intValue, let label = claim["label"]?.stringValue else {
            throw ComponentAdapterError.denied
        }
        let page = try activeBinding(target.pageID)
        let link = try pageConnector(page)
        let settings = components.settings[link.id]
        let description: String
        let account: String
        switch target.purpose {
        case .draft:
            description = "Recheck for a new local draft · 重新核对以另审本地新草稿"
            account = settings?["connection"]?.uuid.flatMap(connectionLabel) ?? ""
        case .invitation:
            description = "Recheck for a local invitation preview · 重新核对以在本机预览邀请"
            account = settings?["apple"]?["label"]?.stringValue ?? ""
        }
        return [description, "#\(index) · \(label.debugDescription) · \(email)",
                "\(link.entry) · \(account.debugDescription) · \(target.pageID.uuidString)",
                "Nothing will be sent. 不会发送邮件或邀请。"].joined(separator: "\n")
    }
}
