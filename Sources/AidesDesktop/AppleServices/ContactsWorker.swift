import AidesCore
import Contacts
import Foundation

private struct ContactCard {
    struct Entry {
        let id: String
        let label: String
        let value: String
    }

    let id: String
    let names: [String]
    let entries: [Entry]
    let revision: String

    var name: String {
        let full = names.prefix(2).filter { !$0.isEmpty }.joined(separator: " ")
        if !full.isEmpty { return full }
        return names[2].isEmpty ? "—" : names[2]
    }

    static let basic = [CNContactIdentifierKey, CNContactGivenNameKey, CNContactFamilyNameKey,
                        CNContactOrganizationNameKey]

    static func keys(_ field: ContactField) -> [String] {
        switch field {
        case .name: basic
        case .phone: basic + [CNContactPhoneNumbersKey]
        case .email: basic + [CNContactEmailAddressesKey]
        }
    }

    static func keys(_ draft: ContactDraft) -> [String] {
        basic + (draft.email == nil ? [] : [CNContactEmailAddressesKey])
            + (draft.phone == nil ? [] : [CNContactPhoneNumbersKey])
    }

    init(_ contact: CNContact, id: String, field: ContactField = .name) {
        self.id = id
        names = [contact.givenName, contact.familyName, contact.organizationName]
        func item(_ key: String, _ label: String?, _ value: String) -> Entry {
            Entry(id: ContactSource.digest([id, field.rawValue, key]),
                  label: label.map(CNLabeledValue<NSString>.localizedString(forLabel:)) ?? "", value: value)
        }
        switch field {
        case .name: entries = []
        case .email: entries = contact.emailAddresses.map { item($0.identifier, $0.label, $0.value as String) }
        case .phone: entries = contact.phoneNumbers.map { item($0.identifier, $0.label, $0.value.stringValue) }
        }
        revision = ContactSource.digest([id, field.rawValue] + names + entries.flatMap { [$0.id, $0.label, $0.value] })
    }

    func row() throws -> ComponentJSON {
        guard names.allSatisfy({ $0.utf8.count <= 510 }) else { throw AppleFailure.tooLarge }
        return .object(["id": .string(id), "name": .string(name), "givenName": .string(names[0]),
                        "familyName": .string(names[1]), "organization": .string(names[2])])
    }

    func details(field: ContactField, page: ContactPage) throws -> ComponentJSON {
        let items = try entries.dropFirst(page.offset).prefix(page.limit).map { entry -> ComponentJSON in
            guard entry.label.utf8.count <= 256, entry.value.utf8.count <= 512 else { throw AppleFailure.tooLarge }
            return .object(["id": .string(entry.id), "label": .string(entry.label), "value": .string(entry.value)])
        }
        return try page.output(items, more: page.offset + items.count < entries.count,
                               extra: ["contact": row(), "field": .string(field.rawValue), "revision": .string(revision)])
    }

    static func matches(_ contact: CNContact, _ query: String) -> Bool {
        let names = [contact.givenName, contact.familyName, contact.organizationName]
        let compact = query.filter { !$0.isWhitespace }
        return [names[0] + names[1], names[1] + names[0], names[2]].contains {
            $0.filter { !$0.isWhitespace }.localizedStandardContains(compact)
        }
    }

    func duplicate(of draft: ContactDraft, contact: CNContact) -> Bool {
        func same(_ a: String, _ b: String) -> Bool {
            a.trimmingCharacters(in: .whitespaces).localizedCaseInsensitiveCompare(
                b.trimmingCharacters(in: .whitespaces)) == .orderedSame
        }
        if draft.givenName != nil || draft.familyName != nil {
            if same(names[0] + names[1], (draft.givenName ?? "") + (draft.familyName ?? "")) { return true }
        } else if let organization = draft.organization, same(names[2], organization) { return true }
        if let email = draft.email, contact.emailAddresses.contains(where: { same($0.value as String, email) }) {
            return true
        }
        if let phone = draft.phone, contact.phoneNumbers.contains(where: {
            $0.value.stringValue.filter(\.isNumber) == phone.filter(\.isNumber)
        }) { return true }
        return false
    }
}

/// All mutable contact objects stay on this actor. Only the bounded map of
/// session-scoped handles to native identifiers survives an operation.
actor ContactsWorker {
    private let store: any ContactsStore
    private let session = UUID().uuidString
    private var references = [String: String]()

    init(_ store: any ContactsStore) { self.store = store }

    private func requireAccess() throws {
        try Task.checkCancellation()
        guard [.authorized, .limited].contains(store.access) else { throw AppleFailure.revoked }
    }

    func sources() throws -> [ContactSource] {
        try requireAccess()
        let sources = try store.sources()
        guard !sources.isEmpty else { throw AppleFailure.unavailable }
        return sources
    }

    private func source(_ call: AppleInvocation) throws -> ContactSource {
        guard let source = try sources().first(where: { $0.permits(call) }) else { throw AppleFailure.revoked }
        return source
    }

    private func reference(_ identifier: String, _ call: AppleInvocation) -> String {
        ContactSource.digest([session, call.resource, call.origin.uuidString, call.project?.uuidString ?? "", identifier])
    }

    private func remember(_ card: ContactCard, _ contact: CNContact) {
        if references.count >= 2048, let evicted = references.keys.first { references.removeValue(forKey: evicted) }
        references[card.id] = contact.identifier
    }

    private func lookup(_ id: String, _ field: ContactField, _ call: AppleInvocation,
                        _ source: ContactSource) throws -> (CNContact, ContactCard) {
        guard let raw = references[id], reference(raw, call) == id else { throw AppleFailure.conflict }
        let contact = try store.contact(id: raw, source: source.identifier, keys: ContactCard.keys(field))
        guard contact.identifier == raw else { throw AppleFailure.conflict }
        return (contact, ContactCard(contact, id: id, field: field))
    }

    private func list(_ request: AppleServiceRequest, source: ContactSource, page: ContactPage,
                      query: String? = nil, draft: ContactDraft? = nil) throws -> ComponentJSON {
        let call = request.invocation
        var items = [ComponentJSON](), candidates = [String]()
        var count = 0
        let keys = draft.map(ContactCard.keys) ?? ContactCard.basic
        try store.enumerate(source: source.identifier, keys: keys) { contact in
            try Task.checkCancellation()
            guard request.expires > .now else { throw AppleFailure.timeout }
            if let query, !ContactCard.matches(contact, query) { return true }
            let card = ContactCard(contact, id: reference(contact.identifier, call))
            if let draft {
                if !card.duplicate(of: draft, contact: contact) { return true }
                guard candidates.count <= 10_000 else { throw AppleFailure.tooLarge }
                candidates.append(card.revision)
            }
            if count >= page.offset && items.count < page.limit {
                items.append(try card.row())
                remember(card, contact)
            }
            count += 1
            return draft != nil || count <= page.offset + page.limit
        }
        var extra = [String: ComponentJSON]()
        if let draft {
            let review = ContactSource.digest([session, call.resource, call.origin.uuidString, call.project?.uuidString ?? ""]
                                             + draft.values + candidates.sorted())
            extra["review"] = .string(review)
            extra["hasDuplicates"] = .bool(!candidates.isEmpty)
        }
        return page.output(items, more: count > page.offset + items.count, extra: extra)
    }

    private func edit(_ contact: CNMutableContact, changes: ContactDraft, index: Int?) {
        if let given = changes.givenName { contact.givenName = given }
        if let family = changes.familyName { contact.familyName = family }
        if let org = changes.organization { contact.organizationName = org }
        if let email = changes.email {
            if let index {
                contact.emailAddresses[index] = contact.emailAddresses[index].settingValue(email as NSString)
            } else { contact.emailAddresses.append(CNLabeledValue(label: CNLabelOther, value: email as NSString)) }
        }
        if let phone = changes.phone {
            let value = CNPhoneNumber(stringValue: phone)
            if let index { contact.phoneNumbers[index] = contact.phoneNumbers[index].settingValue(value) }
            else { contact.phoneNumbers.append(CNLabeledValue(label: CNLabelOther, value: value)) }
        }
    }

    private func contents(_ contact: CNContact, changes: ContactDraft) -> [String] {
        var result = [contact.givenName, contact.familyName, contact.organizationName]
        if changes.email != nil { result += contact.emailAddresses.map { $0.value as String } }
        if changes.phone != nil { result += contact.phoneNumbers.map { $0.value.stringValue } }
        return result
    }

    func execute(_ request: AppleServiceRequest, operation: ContactOperation) async throws -> ComponentJSON {
        let call = request.invocation
        try await request.check()
        let source = try source(call)
        let result: ComponentJSON
        switch operation {
        case let .search(query, page):
            result = try list(request, source: source, page: page, query: query)
        case let .duplicates(draft, page):
            result = try list(request, source: source, page: page, draft: draft)
        case let .get(id, field, page):
            let (_, card) = try lookup(id, field, call, source)
            result = try card.details(field: field, page: page)
        case .create, .update:
            return try await mutate(request, operation: operation, source: source)
        }
        try await request.check()
        _ = try self.source(call)
        return result
    }

    private func mutate(_ request: AppleServiceRequest, operation: ContactOperation,
                        source: ContactSource) async throws -> ComponentJSON {
        let call = request.invocation
        let change: ContactDraft
        let creating: Bool
        let contact: CNMutableContact
        // No suspension point between the final version check and save.
        try await request.check()
        _ = try self.source(call)
        switch operation {
        case let .create(draft, review, separate):
            let fresh = try list(request, source: source, page: ContactPage(offset: 0, limit: 0), draft: draft)
            guard fresh["review"] == .string(review),
                  separate || fresh["hasDuplicates"] == .bool(false) else { throw AppleFailure.conflict }
            // Duplicate checks may enumerate many records. Revalidate the lease
            // and source after the scan before committing a new record.
            try await request.check()
            _ = try self.source(call)
            contact = CNMutableContact()
            change = draft
            creating = true
            edit(contact, changes: draft, index: nil)
        case let .update(id, name, field, revision, entry, previous, changes):
            let (original, card) = try lookup(id, field, call, source)
            guard revision == card.revision, card.name == name,
                  let mutable = original.mutableCopy() as? CNMutableContact else { throw AppleFailure.conflict }
            var index: Int?
            if let entry {
                let indices = card.entries.indices.filter { card.entries[$0].id == entry }
                guard indices.count == 1, card.entries[indices[0]].value == previous else { throw AppleFailure.conflict }
                index = indices[0]
            }
            contact = mutable
            creating = false
            change = changes
            edit(contact, changes: changes, index: index)
            guard contents(contact, changes: changes) != contents(original, changes: changes) else {
                throw AppleFailure.conflict
            }
        default: throw AppleFailure.invalid
        }

        let expected = contents(contact, changes: change)
        guard request.expires > .now else { throw AppleFailure.timeout }
        try requireAccess()
        try store.save(contact, in: source.identifier, creating: creating)
        let identifier = contact.identifier
        do {
            try await request.check()
            _ = try self.source(call)
            let readback = try store.contact(id: identifier, source: source.identifier, keys: ContactCard.keys(change))
            guard readback.identifier == identifier, contents(readback, changes: change) == expected
            else { throw AppleFailure.partial }
            try await request.check()
            _ = try self.source(call)
            let card = ContactCard(readback, id: reference(identifier, call))
            remember(card, readback)
            return try .object(["contact": card.row(), "verified": .bool(true)])
        } catch {
            // execute succeeded. A lost lease or failed verification is not safe to retry.
            throw AppleFailure.partial
        }
    }
}
