import AidesCore
import Foundation

/// Only the host can vouch for a strong CardDAV revision. Its first approval
/// grants a display, never permission to reuse the rows as ordinary selections.
struct CardDAVRead: Equatable {
    let source: CardDAVSource
    let input: ComponentJSON
    let approval: ComponentJSON
    private(set) var expires: ContinuousClock.Instant?
    private(set) var addresses = [CardDAVAddress]()

    @MainActor
    init?(client: ComponentClient, binding: ComponentJSON, action: ComponentJSON, row: ComponentJSON,
          input: ComponentJSON, request: UUID, pending: ComponentJSON) {
        guard action.fieldID == "emails", action.text("operation") == "emails",
              pending.text("status") == "waiting", pending["approval"] == .string(request.uuidString),
              pending["review"]?.text("operation") == "emails",
              let source = CardDAVSource(client, page: binding),
              let fields = input.objectValue, Set(fields.keys).isSubset(of: ["id", "resource"]),
              !input.fieldID.isEmpty, input.fieldID.utf8.count <= 1024,
              input.fieldID.utf8.elementsEqual(row.fieldID.utf8),
              input["resource"] == nil || input.text("resource").utf8.elementsEqual(source.book.utf8)
        else { return nil }
        self.source = source
        self.input = input
        approval = .string(request.uuidString)
    }

    mutating func accept(_ response: ComponentJSON, approval key: ComponentJSON?) -> Bool {
        guard key == approval, expires == nil, response.text("status") == "ok", response.flag("cardHandoff"),
              let items = response["data"]?.items("items"), (1...64).contains(items.count),
              items.enumerated().allSatisfy({ $0.element["index"]?.intValue == $0.offset + 1 }) else { return false }
        addresses = items.compactMap(CardDAVAddress.init)
        expires = .now.advanced(by: .seconds(300))
        return !addresses.isEmpty
    }

    @MainActor
    func current(_ client: ComponentClient) -> Bool {
        guard let expires, ContinuousClock.now < expires,
              let fresh = CardDAVSource(client, page: source.page) else { return false }
        return fresh == source && fresh.book.utf8.elementsEqual(source.book.utf8)
    }
}

struct CardDAVSource: Equatable {
    let page, link, account: ComponentJSON
    let epoch: UUID
    let generation, book: String
    let permitsStorage: Bool

    @MainActor
    init?(_ client: ComponentClient, page: ComponentJSON) {
        let action = ComponentJSON.object(["operation": .string("emails")])
        guard client.chatProject == nil, page.text("entry") == "carddav",
              let (link, generation) = client.handoffLink(page),
              client.selectionConnector(for: page) == link, link.flag("enabled"),
              link.items("projects").isEmpty, link.text("entry") == "carddav",
              link["installation"] == page["installation"], link.items("resources").count == 1,
              let book = link.strings("resources").first, NextcloudChoice.valid(book, entry: "carddav"),
              page["configuration"]?["resource"] == nil ||
                page["configuration"]?.text("resource").utf8.elementsEqual(book.utf8) == true,
              let package = client.installations.first(where: { $0["id"] == page["installation"] }),
              package["manifest"]?.fieldID == "contacts",
              let connector = package["connectors"]?["carddav"],
              let ceiling = connector["purposeUses"]?.strings("emails"),
              let operation = client.nativeHostOperation(action, page: page),
              operation.text("connection") == "carddav", operation.strings("resources") == ["book"],
              operation.strings("availability") == ["view"], Set(operation.strings("effects")) == ["read","outbound"],
              let execution = operation["execution"], execution.text("capability") == "service",
              execution.text("action") == "read", execution["profile"]?.fieldID == "carddav",
              let account = client.availableAccounts.first(where: { $0["id"] == link["connection"] }),
              account.text("origin") == "https://carddav.invalid", account.text("method") == "appPassword",
              Set(account.strings("scopes")).isSuperset(of: ["card.read","card.email"]),
              let service = ServiceResourceSelection(connector: connector, entry: "carddav", installation: page.text("installation")),
              service.accepts(account), account.strings("serviceOperations").contains("emails")
        else { return nil }
        var uses = Set(ceiling).intersection(link["dataPurposes"] == nil ? ["display"] : link.strings("dataPurposes"))
        if let rules = link["resourcePurposes"] {
            guard let key = rules.objectValue?.keys.first(where: { $0.utf8.elementsEqual(book.utf8) }) else { return nil }
            uses.formIntersection(rules.strings(key))
        }
        guard uses.contains("display") else { return nil }
        self.page = page
        self.link = link
        self.account = account
        epoch = client.epoch
        self.generation = generation
        self.book = book
        permitsStorage = uses.contains("storage")
    }
}

struct CardDAVAddress: Identifiable, Equatable {
    let id: Int
    let label, value: String

    init?(_ item: ComponentJSON) {
        guard item.objectValue?.count == 3, let index = item["index"]?.intValue, (1...64).contains(index),
              let label = item["label"]?.stringValue, label.unicodeScalars.count <= 256,
              !label.unicodeScalars.contains(where: { $0.properties.isBidiControl || CharacterSet.controlCharacters.contains($0) }),
              let value = item["value"]?.stringValue, ContactDraft.validEmail(value) else { return nil }
        id = index
        self.label = label
        self.value = value
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.id == rhs.id && lhs.label.utf8.elementsEqual(rhs.label.utf8) && lhs.value.utf8.elementsEqual(rhs.value.utf8)
    }

    func matches(_ response: ComponentJSON) -> Bool {
        guard response.text("status") == "ok", let rows = response["data"]?.items("items"),
              (id...64).contains(rows.count), rows.enumerated().allSatisfy({ $0.element["index"]?.intValue == $0.offset + 1 })
        else { return false }
        return Self(rows[id - 1]) == self
    }
}

/// No contact record or list of addresses is carried to the destination.
struct CardDAVSelection {
    let source: CardDAVSource
    let input, approval: ComponentJSON
    let address: CardDAVAddress
    let expires: ContinuousClock.Instant
    let recheck = UUID()

    init?(_ read: CardDAVRead, address: CardDAVAddress) {
        guard let expires = read.expires, read.addresses.contains(address) else { return nil }
        source = read.source
        input = read.input
        approval = read.approval
        self.address = address
        self.expires = expires
    }

    @MainActor
    func current(_ client: ComponentClient, destination: ContactDestination) -> Bool {
        guard ContinuousClock.now < expires, destination.source == source.page,
              destination.sourceLink == source.link, destination.sourceGeneration == source.generation,
              destination.calendar != nil || source.permitsStorage,
              let live = CardDAVSource(client, page: source.page) else { return false }
        return live == source && live.book.utf8.elementsEqual(source.book.utf8)
    }

    func recheckFields(_ destination: ContactDestination, delivery: UUID) -> [String: ComponentJSON] {
        let claim = ComponentJSON.object([
            "approval": approval, "index": .number(Double(address.id)), "label": .string(address.label),
            "value": .string(address.value), "target": .string(destination.id),
            "version": destination.view["version"] ?? .null, "connector": .string(destination.link.fieldID),
            "connectorVersion": destination.link["version"] ?? .null, "generation": .string(destination.generation),
            "purpose": .string(destination.calendar == nil ? "draft" : "invitation"), "request": .string(delivery.uuidString)
        ])
        return ["operation": .string("emails"), "source": .string("emails"), "readOnly": .bool(false),
                "input": input, "requestID": .string(recheck.uuidString), "contactHandoff": claim,
                "workspaceID": .string(destination.workspace.uuidString)]
    }

    func draftProof(_ workspace: UUID) -> ComponentJSON {
        .object(["workspace": .string(workspace.uuidString), "generation": .string(source.generation),
                 "page": .string(source.page.fieldID), "version": source.page["version"] ?? .null,
                 "connector": .string(source.link.fieldID), "connectorVersion": source.link["version"] ?? .null,
                 "cardApproval": .string(recheck.uuidString)])
    }

    @MainActor
    func authorizePreview(_ client: ComponentClient, destination: ContactDestination, delivery: UUID,
                          validate: () async throws -> Void) async throws {
        let claim = ComponentJSON.object(["approval": .string(recheck.uuidString), "request": .string(delivery.uuidString)])
        let start = ContinuousClock.now
        let response = try await client.pageRequest("page", binding: destination.view, fields: [
            "workspaceID": .string(destination.workspace.uuidString), "contactInvitation": claim
        ])
        guard response.objectValue?.count == 2, response["contactInvitation"] == claim,
              let ttl = response["milliseconds"]?.intValue, (1...5000).contains(ttl) else { throw AppleFailure.revoked }
        try await validate()
        guard start.duration(to: .now) < .milliseconds(ttl) else { throw AppleFailure.revoked }
    }
}
