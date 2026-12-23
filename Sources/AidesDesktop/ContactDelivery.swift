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
    private func contactLink(_ view: ComponentJSON) -> (ComponentJSON, String)? {
        guard UUID(uuidString: view.fieldID) != nil, view["version"]?.intValue != nil,
              let link = bindings.first(where: { $0["id"] == view["connector"] }),
              UUID(uuidString: link.fieldID) != nil,
              let package = installations.first(where: { $0["id"] == view["installation"] }),
              package.canJoinArea, isMember(package),
              let generation = package["generation"]?.stringValue, UUID(uuidString: generation) != nil,
              package["manifest"]?.items("views").first(where: { $0.fieldID == view.text("entry") })?
                .strings("requires") == ["connector:" + link.text("entry")] else { return nil }
        return (link, generation)
    }

    private func contactDevice(_ view: ComponentJSON, _ link: ComponentJSON, profile: String, operation: String) -> UUID? {
        let action = ComponentJSON.object(["operation": .string(operation)])
        guard let op = nativeHostOperation(action, page: view),
              AppleRoute.resolve(op, caller: "view")?.profile == profile,
              link.strings("resources").contains("apple"), let apple = link["apple"],
              apple.text("profile") == profile, apple["revision"] == link["version"],
              !apple.text("label").trimmed.isEmpty, apple.strings("actions").contains(operation)
        else { return nil }
        return UUID(uuidString: apple.text("device"))
    }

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
        guard areaEnabled, project == nil, let workspace = UUID(uuidString: catalog?.text("workspaceID") ?? ""),
              views.contains(source), let (origin, original) = contactLink(source),
              contactDevice(source, origin, profile: "apple.contacts", operation: "get") != nil else { return [] }
        return views.compactMap { view in
            guard view["installation"] != source["installation"],
                  let (link, generation) = contactLink(view) else { return nil }
            let purpose: ContactDestination.Purpose
            if let device = contactDevice(view, link, profile: "apple.calendar", operation: "create") {
                purpose = .invitation(device)
            } else if let account = localDraftAccount(view, link) {
                purpose = .draft(account)
            } else { return nil }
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
    let selection: ContactAddressSelection
    private let client: ComponentClient
    private let online: () -> Bool
    private let discover: () async throws -> [AppleDeviceStatus]
    private var closed = false
    private(set) var busy = false
    private(set) var waiting: ComponentJSON?
    private(set) var outcome: Outcome?

    init(client: ComponentClient, destination: ContactDestination, selection: ContactAddressSelection,
         online: @escaping () -> Bool, discover: @escaping () async throws -> [AppleDeviceStatus]) {
        self.client = client
        self.destination = destination
        self.selection = selection
        self.online = online
        self.discover = discover
    }

    var current: Bool { !closed && online() && destination.current(client) }

    private func check() throws {
        try Task.checkCancellation()
        guard current else { throw AppleFailure.revoked }
    }

    private func freshAddress() async throws -> String {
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
        var requested = false
        do {
            try check()
            try await validateDestination()
            let address = try await freshAddress()
            await client.refresh(force: true)
            try check()
            if destination.calendar != nil {
                outcome = .preview(address)
                return
            }
            var fields = Dictionary(uniqueKeysWithValues: Self.fields.map { ($0, ComponentJSON.string("")) })
            fields["to"] = .string(address)
            fields["subject"] = .string(subject)
            fields["body"] = .string(body)
            let key = ComponentJSON.string(id.uuidString)
            requested = true
            let result = try await client.pageRequest("invoke", binding: destination.view, fields: [
                "operation": .string("localdraft"), "source": .string("localdraft"), "input": .object(fields),
                "workspaceID": .string(destination.workspace.uuidString), "readOnly": .bool(false), "requestID": key
            ])
            try check()
            guard result.text("status") == "waiting", result["approval"] == key,
                  result["review"]?.text("operation") == "localdraft", !result.text("summary").isEmpty
            else { outcome = Self.receipt(result, approved: false); return }
            waiting = result
        } catch let failure as AppleFailure {
            outcome = requested ? .unknown : .unavailable(AppleSourceAvailability.message(failure))
        } catch {
            outcome = requested ? .unknown : .failed
        }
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

    func decide(_ pending: ComponentJSON, allow: Bool) async {
        guard current, !busy, pending == waiting else { return }
        waiting = nil
        busy = true
        defer { busy = false }
        do {
            let result = try await client.pageRequest("approve", binding: destination.view, fields: [
                "approval": .string(id.uuidString), "allow": .bool(allow),
                "workspaceID": .string(destination.workspace.uuidString)
            ])
            try check()
            outcome = Self.receipt(result, approved: allow)
        } catch { outcome = .unknown }
    }

    func pickup(_ pending: ComponentJSON, interval: Duration = .seconds(2)) async {
        guard let result = await client.pickup(pending, binding: destination.view, visible: {
            self.current && self.waiting == pending
        }, interval: interval), current, waiting == pending else { return }
        waiting = nil
        outcome = Self.receipt(result, approved: true)
    }

    func close() {
        closed = true
        waiting = nil
        outcome = nil
    }
}
