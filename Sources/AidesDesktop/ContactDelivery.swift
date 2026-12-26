import AidesCore
import Foundation
import Observation

/// The picker captures both grants. A label is for display only. In particular,
/// an account or installation change must never redirect an in-progress draft.
struct ContactDestination: Identifiable, Equatable {
    enum Purpose: Equatable {
        case draft(ComponentJSON)
        case invitation(UUID)
    }

    let source: ComponentJSON
    let sourceLink: ComponentJSON
    let view: ComponentJSON
    let link: ComponentJSON
    let generation: String
    let sourceGeneration: String
    let purpose: Purpose
    let workspace: UUID
    let epoch: UUID
    var id: String { view.fieldID }

    var calendar: UUID? {
        if case .invitation(let device) = purpose { return device }
        return nil
    }

    @MainActor func current(_ client: ComponentClient) -> Bool {
        epoch == client.epoch && client.contactDestinations(from: source).contains(self)
    }
}

extension ComponentClient {
    private func localDraftAccount(_ view: ComponentJSON, _ link: ComponentJSON) -> ComponentJSON? {
        guard link["entry"] == view["entry"],
              let account = availableAccounts.first(where: {
                  $0["id"] == link["connection"] && $0["installation"] == link["installation"] &&
                  $0["entry"] == link["entry"] && $0["declaration"] == link["entry"]
              }), UUID(uuidString: account.fieldID) != nil, account.strings("scopes").contains("mail.draft"),
              ComponentMailProfile.account(account) != nil ||
                MailOAuthProvider(rawValue: link.text("entry"))?.matches(account) == true ||
                (link.text("entry") == "gmail" && account.text("origin") == "https://gmail.googleapis.com" &&
                    account.text("method") == "oauth"),
              let operation = mailOperation("localdraft", action: "create", view: view),
              Set(operation.strings("effects")) == ["create", "outbound"],
              operation.items("resources").isEmpty else { return nil }
        return account
    }

    func contactDestinations(from source: ComponentJSON) -> [ContactDestination] {
        let views = pages("view")
        let card = CardDAVSource(self, page: source)
        guard areaEnabled, project == nil, let workspace = UUID(uuidString: catalog?.text("workspaceID") ?? ""),
              views.contains(source), let (origin, original) = handoffLink(source),
              card != nil || handoffDevice(source, origin, profile: "apple.contacts", operation: "get") != nil else { return [] }
        return views.compactMap { view in
            guard view["installation"] != source["installation"],
                  let (link, generation) = handoffLink(view) else { return nil }
            let purpose: ContactDestination.Purpose
            if let device = handoffDevice(view, link, profile: "apple.calendar", operation: "create") {
                purpose = .invitation(device)
            } else if card?.permitsStorage ?? selectionMayRetain(from: source), let account = localDraftAccount(view, link) {
                purpose = .draft(account)
            } else { return nil }
            if card != nil {
                let name: String
                switch purpose {
                case .draft: name = "email"
                case .invitation: name = "calendar"
                }
                guard selectionConnector(for: view) == link, link.flag("enabled"), link.items("projects").isEmpty,
                      link["installation"] == view["installation"],
                      installations.first(where: { $0["id"] == view["installation"] })?["manifest"]?.fieldID == name
                else { return nil }
            }
            return ContactDestination(source: source, sourceLink: origin, view: view, link: link,
                                      generation: generation, sourceGeneration: original, purpose: purpose,
                                      workspace: workspace, epoch: epoch)
        }
    }
}

/// A native, single-use handoff. Selecting a destination or typing never
/// requests a contact, opens a mailbox, writes an event or sends a message.
@MainActor @Observable
final class ContactDelivery: Identifiable {
    enum Outcome: Equatable {
        case preview(String), saved, denied, failed, unknown, unavailable(String)
    }
    let id = UUID()
    let destination: ContactDestination
    enum Recipient {
        case apple(ContactAddressSelection)
        case card(CardDAVSelection)
    }

    private let recipient: Recipient
    private var draft: (subject: String, body: String)?
    var card: CardDAVSelection? {
        if case .card(let selection) = recipient { return selection }
        return nil
    }
    var address: String {
        switch recipient {
        case .apple(let selection): selection.expected
        case .card(let selection): selection.address.value
        }
    }
    var checkingCard: Bool {
        guard let card, let waiting else { return false }
        return waiting["approval"] == .string(card.recheck.uuidString)
    }
    var reviewBinding: ComponentJSON { checkingCard ? destination.source : destination.view }
    private let client: ComponentClient
    private let online: () -> Bool
    private let discover: () async throws -> [AppleDeviceStatus]
    private var closed = false
    private(set) var busy = false
    private(set) var waiting: ComponentJSON?
    private(set) var outcome: Outcome?

    convenience init(client: ComponentClient, destination: ContactDestination, selection: ContactAddressSelection,
                     online: @escaping () -> Bool, discover: @escaping () async throws -> [AppleDeviceStatus]) {
        self.init(client: client, destination: destination, recipient: .apple(selection), online: online, discover: discover)
    }

    init(client: ComponentClient, destination: ContactDestination, recipient: Recipient,
         online: @escaping () -> Bool, discover: @escaping () async throws -> [AppleDeviceStatus]) {
        self.client = client
        self.destination = destination
        self.recipient = recipient
        self.online = online
        self.discover = discover
    }

    var current: Bool {
        guard !closed, online(), destination.current(client) else { return false }
        if let card { return card.current(client, destination: destination) }
        return destination.sourceLink["apple"] != nil
    }

    private func check() throws {
        try Task.checkCancellation()
        guard current else { throw AppleFailure.revoked }
    }

    private func freshAddress(_ selection: ContactAddressSelection) async throws -> String {
        let input: ComponentJSON = .object(["id": .string(selection.contact), "field": .string("email"),
                                           "offset": .number(Double(selection.offset))])
        // "get" is an explicit view action, never an automatic data source.
        let response = try await client.pageRequest("invoke", binding: destination.source, fields: [
            "source": .string("get"), "operation": .string("get"), "input": input,
            "requestID": .string(UUID().uuidString), "readOnly": .bool(false)
        ])
        try check()
        if let failure = AppleFailure(rawValue: response.text("appleFailure")) { throw failure }
        guard response.text("status") == "ok", let data = response["data"] else { throw AppleFailure.unauthorized }
        return try ContactHandoff.selectedEmail(from: data, contact: selection.contact, revision: selection.revision,
                                                entry: selection.entry, expected: selection.expected)
    }

    private static let fields = ["from", "to", "cc", "bcc", "replyTo", "subject", "body", "source",
                                 "sourceTitle", "attachments", "local", "revision"]

    private func validateDestination() async throws {
        let result = try await client.pageRequest("page", binding: destination.view,
            fields: ["workspaceID": .string(destination.workspace.uuidString)])
        try check()
        let actions = result["page"]?.items("actions") ?? []
        switch destination.purpose {
        case .draft:
            let expected = Dictionary(uniqueKeysWithValues: Self.fields.map { ($0, ComponentJSON.string("$state." + $0)) })
            guard actions.contains(where: {
                $0.fieldID == "localdraft" && $0.text("operation") == "localdraft" && $0["input"] == .object(expected)
            }) else { throw AppleFailure.unsupported }
        case .invitation(let device):
            guard actions.contains(where: { $0.text("operation") == "create" }) else { throw AppleFailure.unsupported }
            let status = try await discover().first { $0.device == device }
            try check()
            if let failure = AppleSourceAvailability.problem(status, profile: "apple.calendar", actions: ["create"], local: false) {
                throw failure
            }
            let access = status?.capabilities.services.first { $0.profile == "apple.calendar" }?.access
            guard access == .authorized || access == .writeOnly else { throw AppleFailure.unauthorized }
        }
    }

    /// Only the selected address survives this projection. Even the draft ID
    /// and revision are blank so the operation cannot replace another draft.
    func confirm(subject: String, body: String) async {
        guard !busy, outcome == nil, waiting == nil else { return }
        busy = true
        defer { busy = false }
        do {
            try check()
            try await validateDestination()
            switch recipient {
            case .apple(let selection):
                let fresh = try await freshAddress(selection)
                await client.refresh(force: true)
                try check()
                if destination.calendar != nil { outcome = .preview(fresh) }
                else { await requestDraft(subject: subject, body: body) }
            case .card(let selection):
                let result = try await client.pageRequest("invoke", binding: destination.source,
                    fields: selection.recheckFields(destination, delivery: id))
                try check()
                guard result.text("status") == "waiting", result["approval"] == .string(selection.recheck.uuidString),
                      result["review"]?.text("operation") == "emails", !result.text("summary").isEmpty
                else { outcome = Self.receipt(result, approved: false); return }
                if destination.calendar == nil { draft = (subject, body) }
                waiting = result
            }
        } catch let failure as AppleFailure {
            outcome = .unavailable(AppleSourceAvailability.message(failure))
        } catch { outcome = .failed }
    }

    private func requestDraft(subject: String, body: String) async {
        var requested = false
        do {
            try check()
            var fields = Dictionary(uniqueKeysWithValues: Self.fields.map { ($0, ComponentJSON.string("")) })
            fields["to"] = .string(address)
            fields["subject"] = .string(subject)
            fields["body"] = .string(body)
            let key = ComponentJSON.string(id.uuidString)
            var request: ComponentClient.Payload = [
                "operation": .string("localdraft"), "source": .string("localdraft"), "input": .object(fields),
                "workspaceID": .string(destination.workspace.uuidString), "readOnly": .bool(false), "requestID": key
            ]
            if let card { request["selectionSource"] = card.draftProof(destination.workspace) }
            else { request = try client.selectionFields(destination.source, request) }
            requested = true
            let result = try await client.pageRequest("invoke", binding: destination.view, fields: request)
            try check()
            guard result.text("status") == "waiting", result["approval"] == key,
                  result["review"]?.text("operation") == "localdraft", !result.text("summary").isEmpty
            else { outcome = Self.receipt(result, approved: false); return }
            waiting = result
        } catch { outcome = requested ? .unknown : .failed }
    }

    static func receipt(_ result: ComponentJSON, approved: Bool) -> Outcome {
        switch result.text("status") {
        case "denied", "cancelled": return .denied
        case "failed": return .failed
        case "ok" where approved:
            guard let data = result["data"], data.text("status") == "verified",
                  UUID(uuidString: data.text("local")) != nil, UUID(uuidString: data.text("revision")) != nil
            else { return .unknown }
            return .saved
        default: return .unknown
        }
    }

    private func finish(_ result: ComponentJSON, allowed: Bool) async throws {
        try check()
        guard checkingCard, let card else {
            waiting = nil
            outcome = Self.receipt(result, approved: allowed)
            return
        }
        defer { draft = nil }
        guard allowed, card.address.matches(result) else {
            waiting = nil
            outcome = result.text("status") == "ok" ? .failed : Self.receipt(result, approved: false)
            return
        }
        await client.refresh(force: true)
        try check()
        try await validateDestination()
        if destination.calendar != nil {
            try await card.authorizePreview(client, destination: destination, delivery: id) {
                try self.check()
                try await self.validateDestination()
            }
            try check()
            outcome = .preview(address)
        } else if let draft {
            await requestDraft(subject: draft.subject, body: draft.body)
        } else { outcome = .failed }
        if outcome != nil { waiting = nil }
    }

    func decide(_ pending: ComponentJSON, allow: Bool) async {
        guard current, !busy, pending == waiting, let approval = pending["approval"] else { return }
        busy = true
        defer { busy = false }
        do {
            let result = try await client.pageRequest("approve", binding: reviewBinding, fields: [
                "approval": approval, "allow": .bool(allow),
                "workspaceID": .string(destination.workspace.uuidString)
            ])
            try await finish(result, allowed: allow)
        } catch { waiting = nil; draft = nil; outcome = .unknown }
    }

    func pickup(_ pending: ComponentJSON, interval: Duration = .seconds(2)) async {
        guard let result = await client.pickup(pending, binding: reviewBinding, visible: {
            self.current && !self.busy && self.waiting == pending
        }, interval: interval), current, !busy, waiting == pending else { return }
        busy = true
        defer { busy = false }
        do { try await finish(result, allowed: true) }
        catch { waiting = nil; draft = nil; outcome = .unknown }
    }

    func close() {
        closed = true
        draft = nil
        waiting = nil
        outcome = nil
    }
}
