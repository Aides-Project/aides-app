import AidesCore
import Contacts
import Foundation

/// The synchronous store boundary runs on the Contacts worker, never the UI actor.
/// The worker does not retain fetched records between requests.
protocol ContactsStore: Sendable {
    var access: AppleAccess { get }
    func requestAccess() async throws
    func sources() throws -> [ContactSource]
    func enumerate(source: String, keys: [String], visit: (CNContact) throws -> Bool) throws
    func contact(id: String, source: String, keys: [String]) throws -> CNContact
    func save(_ contact: CNMutableContact, in source: String, creating: Bool) throws
}

struct SystemContactsStore: ContactsStore {
    var access: AppleAccess {
        guard ApplePrivacy.permits(profile: "apple.contacts") else { return .unavailable }
        switch CNContactStore.authorizationStatus(for: .contacts) {
        case .authorized: return .authorized
        case .notDetermined: return .notDetermined
        case .denied: return .denied
        case .restricted: return .restricted
        case .limited: return .limited
        @unknown default: return .unavailable
        }
    }

    func requestAccess() async throws {
        guard access == .notDetermined else { throw AppleFailure.unauthorized }
        _ = try await CNContactStore().requestAccess(for: .contacts)
    }

    private func open() throws -> CNContactStore {
        guard [.authorized, .limited].contains(access) else { throw AppleFailure.revoked }
        try Task.checkCancellation()
        return CNContactStore()
    }

    func sources() throws -> [ContactSource] {
        try open().containers(matching: nil).map { container in
            let kind: String
            switch container.type {
            case .local: kind = "Local"
            case .cardDAV: kind = "CardDAV"
            case .exchange: kind = "Exchange"
            default: kind = "Contacts"
            }
            return ContactSource(identifier: container.identifier, name: container.name, kind: kind)
        }
    }

    static func fetch(keys: [String], predicate: NSPredicate) -> CNContactFetchRequest {
        let request = CNContactFetchRequest(keysToFetch: keys as [CNKeyDescriptor])
        request.predicate = predicate
        // The unified view can combine records from other accounts.
        request.unifyResults = false
        return request
    }

    func enumerate(source: String, keys: [String], visit: (CNContact) throws -> Bool) throws {
        let request = Self.fetch(keys: keys, predicate: CNContact.predicateForContactsInContainer(withIdentifier: source))
        var failure: Error?
        try open().enumerateContacts(with: request) { contact, stop in
            do { if try !visit(contact) { stop.pointee = true } }
            catch { failure = error; stop.pointee = true }
        }
        if let failure { throw failure }
    }

    private func requireMembership(of id: String, in source: String, store: CNContactStore) throws {
        let predicate = CNContainer.predicateForContainerOfContact(withIdentifier: id)
        guard try store.containers(matching: predicate).map(\.identifier) == [source] else { throw AppleFailure.conflict }
    }

    func contact(id: String, source: String, keys: [String]) throws -> CNContact {
        let store = try open()
        try requireMembership(of: id, in: source, store: store)
        let request = Self.fetch(keys: keys, predicate: CNContact.predicateForContacts(withIdentifiers: [id]))
        var contacts = [CNContact]()
        try store.enumerateContacts(with: request) { contact, _ in contacts.append(contact) }
        guard contacts.count == 1, contacts[0].identifier == id else { throw AppleFailure.conflict }
        try requireMembership(of: id, in: source, store: store)
        return contacts[0]
    }

    func save(_ contact: CNMutableContact, in source: String, creating: Bool) throws {
        let store = try open()
        let request = CNSaveRequest()
        if creating {
            request.add(contact, toContainerWithIdentifier: source)
        } else {
            try requireMembership(of: contact.identifier, in: source, store: store)
            request.update(contact)
        }
        try Task.checkCancellation()
        do { try store.execute(request) }
        catch { throw Self.failure(error, saving: true) }
    }

    /// CNError may contain entire affected contacts and identifiers in userInfo.
    /// Never forward the original error or localized description.
    static func failure(_ error: Error, saving: Bool = false) -> AppleFailure {
        if let failure = error as? AppleFailure { return failure }
        if error is CancellationError { return saving ? .unknown : .cancelled }
        if let failure = error as? CNError {
            switch failure.code {
            case .authorizationDenied, .unauthorizedKeys: return .revoked
            case .recordNotWritable, .parentContainerNotWritable, .noAccessableWritableContainers,
                 .policyViolation: return .unauthorized
            case .recordDoesNotExist, .parentRecordDoesNotExist, .insertedRecordAlreadyExists,
                 .recordIdentifierInvalid: return .conflict
            case .validationMultipleErrors, .validationTypeMismatch: return .invalid
            default: break
            }
        }
        return saving ? .unknown : .unavailable
    }
}
