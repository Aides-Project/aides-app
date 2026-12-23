import AidesCore
import Contacts
import Foundation
import Testing
@testable import AidesDesktop

// One private instance per test. Operations run serially, with fixture changes
// only between awaited operations. No CNContactStore is ever opened here.
final class SyntheticContacts: ContactsStore, @unchecked Sendable {
    var access = AppleAccess.authorized
    var records = [CNContact]()
    var fields = [[String]]()
    var available = [ContactSource(identifier: "private-container", name: "Synthetic", kind: "local")]
    var prompts = 0
    var saves = 0
    var revokeOnSave = false
    var saveFailure: AppleFailure?
    var granted = true

    func requestAccess() async throws {
        prompts += 1
        access = granted ? .authorized : .denied
    }

    func sources() throws -> [ContactSource] { available }

    func add(_ first: String, _ address: String) {
        let record = CNMutableContact()
        record.givenName = first
        record.organizationName = "Synthetic Group"
        record.emailAddresses = [CNLabeledValue(label: CNLabelHome, value: address as NSString),
                                 CNLabeledValue(label: CNLabelWork, value: "work@example.org")]
        record.phoneNumbers = [CNLabeledValue(label: CNLabelWork, value: CNPhoneNumber(stringValue: "555-0100"))]
        records.append(record.copy() as! CNContact)
    }

    func enumerate(source: String, keys: [String], visit: (CNContact) throws -> Bool) throws {
        guard source == "private-container" else { throw AppleFailure.revoked }
        fields.append(keys)
        for record in records { if try !visit(record) { break } }
    }

    func contact(id: String, source: String, keys: [String]) throws -> CNContact {
        guard source == "private-container", let match = records.first(where: { $0.identifier == id })
        else { throw AppleFailure.conflict }
        fields.append(keys)
        return match
    }

    func save(_ contact: CNMutableContact, in source: String, creating: Bool) throws {
        guard source == "private-container" else { throw AppleFailure.revoked }
        saves += 1
        if let saveFailure { throw saveFailure }
        if creating { records.append(contact.copy() as! CNContact) }
        else if let index = records.firstIndex(where: { $0.identifier == contact.identifier }) {
            records[index] = contact.copy() as! CNContact
        } else { throw AppleFailure.conflict }
        if revokeOnSave { access = .denied }
    }
}

private struct ContactsRun {
    let context = ContactsFixture()
    let store: SyntheticContacts
    let worker: ContactsWorker

    init() {
        store = SyntheticContacts()
        worker = ContactsWorker(store)
    }

    func run(_ operation: String, _ input: [String: ComponentJSON],
             validate: @escaping @Sendable () async throws -> Void = {}) async throws -> ComponentJSON {
        let resource = context.source.reference(context.call("selectSource", [:]), actions: ContactSource.operations)
        let call = context.call(operation, input, resource: resource)
        let request = AppleServiceRequest(invocation: call, expires: .distantFuture, validate: validate)
        return try await worker.execute(request, operation: ContactOperation(call))
    }
}

struct ContactsWorkerTests {
    @Test func minimalSearchAndFieldSpecificPagination() async throws {
        let run = ContactsRun()
        run.store.add("艾", "first@example.org")
        run.store.add("艾", "second@example.org")
        let first = try await run.run("search", ["query": .string("艾"), "limit": .number(1)])
        let next = try #require(first["next"])
        #expect(first["hasMore"] == .bool(true))
        let second = try await run.run("search", ["query": .string("group"), "offset": next])
        let id = try #require(second["items"]?.arrayValue?.first?["id"])
        #expect(first["items"]?.arrayValue?.first?["id"] != id)
        #expect(run.store.fields.allSatisfy { !$0.contains(CNContactEmailAddressesKey) && !$0.contains(CNContactPhoneNumbersKey) })
        let text = String(decoding: try JSONEncoder().encode(first), as: UTF8.self)
        #expect(!text.contains("@") && !text.contains("555") && !text.contains(run.store.records[0].identifier))
        let email = try await run.run("get", ["id": id, "field": .string("email"), "limit": .number(1)])
        #expect(email["items"]?.arrayValue?.first?["value"] == .string("second@example.org"))
        #expect(email["hasMore"] == .bool(true))
        #expect(run.store.fields.last?.contains(CNContactPhoneNumbersKey) == false)
        let phone = try await run.run("get", ["id": id, "field": .string("phone")])
        #expect(phone["items"]?.arrayValue?.first?["value"] == .string("555-0100"))
        #expect(run.store.fields.last?.contains(CNContactEmailAddressesKey) == false)
        #expect(!run.store.fields.joined().contains(CNContactNoteKey))
        let fetch = SystemContactsStore.fetch(keys: run.store.fields[0], predicate: NSPredicate(value: true))
        #expect(!fetch.unifyResults)
        await #expect(throws: AppleFailure.conflict) {
            try await run.run("get", ["id": .string(run.store.records[1].identifier), "field": .string("email")])
        }
    }

    @Test func duplicateReviewCannotBeReusedOrMergeExistingPeople() async throws {
        let run = ContactsRun()
        run.store.add("Sam", "other@example.org")
        let draft: [String: ComponentJSON] = ["givenName": .string("Sam"), "email": .string("sam@example.org")]
        let detected = try await run.run("duplicates", draft)
        #expect(detected["hasDuplicates"] == .bool(true))
        #expect(run.store.fields[0].contains(CNContactEmailAddressesKey))
        #expect(!run.store.fields[0].contains(CNContactPhoneNumbersKey))
        let review = try #require(detected["review"])
        let unconfirmed = draft.merging(["review": review]) { $1 }
        await #expect(throws: AppleFailure.conflict) { try await run.run("create", unconfirmed) }
        let confirmed = unconfirmed.merging(["separate": .bool(true)]) { $1 }
        let altered = confirmed.merging(["email": .string("changed@example.org")]) { $1 }
        await #expect(throws: AppleFailure.conflict) { try await run.run("create", altered) }
        #expect(run.store.saves == 0)
        let created = try await run.run("create", confirmed)
        #expect(created["verified"] == .bool(true))
        #expect(run.store.records.count == 2)
        #expect(run.store.records[0].emailAddresses.first?.value as String? == "other@example.org")
        await #expect(throws: AppleFailure.conflict) { try await run.run("create", confirmed) }
        #expect(run.store.saves == 1)
        let phone = try await run.run("duplicates", ["givenName": .string("Different"), "phone": .string("5550100")])
        #expect(phone["hasDuplicates"] == .bool(true))
    }

    @Test func updateOnlyTheSelectedPersonAndEntry() async throws {
        let run = ContactsRun()
        run.store.add("Sam", "other@example.org")
        run.store.add("Sam", "selected@example.org")
        let search = try await run.run("search", ["query": .string("Sam")])
        let id = try #require(search["items"]?.arrayValue?.last?["id"])
        let details = try await run.run("get", ["id": id, "field": .string("email")])
        let entry = try #require(details["items"]?.arrayValue?.last?["id"])
        let revision = try #require(details["revision"])
        let edit: [String: ComponentJSON] = ["id": id, "revision": revision, "selectedName": .string("Sam"),
            "field": .string("email"), "entry": entry, "previous": .string("work@example.org"),
            "value": .string("new@example.org")]
        for key in ["id", "entry", "revision", "previous", "selectedName"] {
            let changed = edit.merging([key: .string("different")]) { $1 }
            await #expect(throws: AppleFailure.conflict) { try await run.run("update", changed) }
        }
        await #expect(throws: AppleFailure.revoked) {
            try await run.run("update", edit) { throw AppleFailure.revoked }
        }
        #expect(run.store.saves == 0)
        let response = try await run.run("update", edit)
        #expect(response["verified"] == .bool(true))
        #expect(run.store.records[1].emailAddresses.map { $0.value as String } == ["selected@example.org", "new@example.org"])
        #expect(run.store.records[0].emailAddresses.map { $0.value as String } == ["other@example.org", "work@example.org"])
        #expect(run.store.records[1].emailAddresses.last?.label == CNLabelWork)
        await #expect(throws: AppleFailure.conflict) { try await run.run("update", edit) }
        #expect(run.store.saves == 1)
    }

    @Test func appendAndRenamePreserveOtherFields() async throws {
        let run = ContactsRun()
        run.store.add("Sample", "sample@example.org")
        let search = try await run.run("search", ["query": .string("Sample")])
        let id = try #require(search["items"]?.arrayValue?.first?["id"])
        let phone = try await run.run("get", ["id": id, "field": .string("phone")])
        let phoneRevision = try #require(phone["revision"])
        let appended = try await run.run("update", ["id": id, "field": .string("phone"), "revision": phoneRevision,
            "selectedName": .string("Sample"), "value": .string("555-0111")])
        #expect(appended["verified"] == .bool(true))
        let name = try await run.run("get", ["id": id, "field": .string("name")])
        let nameRevision = try #require(name["revision"])
        let renamed = try await run.run("update", ["id": id, "field": .string("name"), "revision": nameRevision,
            "selectedName": .string("Sample"), "givenName": .string("Renamed"),
            "familyName": .string(""), "organization": .string("")])
        #expect(renamed["contact"]?["name"] == .string("Renamed"))
        #expect(run.store.records[0].organizationName == "Synthetic Group")
        #expect(run.store.records[0].emailAddresses.count == 2)
        #expect(run.store.records[0].phoneNumbers.map { $0.value.stringValue } == ["555-0100", "555-0111"])
    }

    @Test func lateRevocationAndUncertainWritesNeverClaimSuccess() async throws {
        for mode in [AppleFailure.unknown, .partial] {
            let run = ContactsRun()
            let draft: [String: ComponentJSON] = ["organization": .string("Example")]
            let preview = try await run.run("duplicates", draft)
            let review = try #require(preview["review"])
            run.store.revokeOnSave = mode == .partial
            run.store.saveFailure = mode == .unknown ? mode : nil
            await #expect(throws: mode) { try await run.run("create", ["organization": .string("Example"), "review": review]) }
            #expect(run.store.saves == 1)
        }
        let sensitive = NSError(domain: CNErrorDomain, code: CNError.Code.authorizationDenied.rawValue,
                                userInfo: [NSLocalizedDescriptionKey: "synthetic@example.org"])
        #expect(SystemContactsStore.failure(sensitive) == .revoked)
        #expect(SystemContactsStore.failure(CancellationError(), saving: true) == .unknown)
    }
}
