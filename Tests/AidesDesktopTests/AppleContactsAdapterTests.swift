import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct AppleContactsAdapterTests {
    private let context = ContactsFixture()
    private func selection(_ actions: [String] = ["search", "get"]) -> AppleSourceRequest {
        let call = context.call("selectSource", ["actions": .array(actions.map(ComponentJSON.string))])
        return AppleSourceRequest(invocation: call, actions: actions, expires: .distantFuture, validate: {})
    }

    private func request(_ operation: String, _ input: [String: ComponentJSON],
                         _ resource: String) -> AppleServiceRequest {
        AppleServiceRequest(invocation: context.call(operation, input, resource: resource), expires: .distantFuture,
                            validate: {})
    }

    @Test func probingAndExecutionCannotPrompt() async throws {
        // An unpackaged process cannot access the real address book, even if
        // launched from a terminal that has already been authorized.
        let system = await AppleContactsAdapter().status()
        #expect(system.access == .unavailable)
        let fake = SyntheticContacts()
        fake.access = .notDetermined
        let adapter = AppleContactsAdapter(store: fake, choose: { _ in 0 })
        let status = await adapter.status()
        #expect(status.access == .notDetermined)
        #expect(status.operations == ContactSource.operations)
        let resource = context.source.reference(selection().invocation, actions: ["search", "get"])
        await #expect(throws: AppleFailure.revoked) {
            try await adapter.execute(request("search", ["query": .string("Test")], resource))
        }
        #expect(fake.fields.isEmpty && fake.prompts == 0)
        fake.granted = false
        await #expect(throws: AppleFailure.unauthorized) { try await adapter.selectSource(selection()) }
        #expect(fake.prompts == 1)
        await #expect(throws: AppleFailure.unauthorized) { try await adapter.selectSource(selection()) }
        #expect(fake.prompts == 1)
    }

    @Test func explicitSelectionHandlesDuplicateAccountNamesAndLostConsent() async throws {
        let fake = SyntheticContacts()
        fake.access = .notDetermined
        fake.available.insert(ContactSource(identifier: "other", name: "Synthetic", kind: "local"), at: 0)
        let adapter = AppleContactsAdapter(store: fake) { labels in
            #expect(Set(labels).count == 2)
            return 1
        }
        let grant = try await adapter.selectSource(selection())
        #expect(fake.prompts == 1)
        #expect(grant.resourceID == context.source.reference(selection().invocation, actions: ["search", "get"]))
        #expect(!grant.label.contains(context.source.identifier))
        fake.available.removeLast()
        await #expect(throws: AppleFailure.revoked) {
            try await adapter.execute(request("search", ["query": .string("Sam")], grant.resourceID))
        }
        let cancelled = AppleContactsAdapter(store: fake, choose: { _ in throw AppleFailure.cancelled })
        await #expect(throws: AppleFailure.cancelled) { try await cancelled.selectSource(selection()) }
        let revoked = AppleContactsAdapter(store: fake) { _ in fake.access = .denied; return 0 }
        await #expect(throws: AppleFailure.revoked) { try await revoked.selectSource(selection()) }
        #expect(fake.fields.isEmpty)
    }

    @Test func disconnectInvalidatesHandlesButKeepsAccountGrant() async throws {
        let fake = SyntheticContacts()
        fake.add("Sample", "sample@example.org")
        let adapter = AppleContactsAdapter(store: fake, choose: { _ in 0 })
        let grant = try await adapter.selectSource(selection())
        let query = request("search", ["query": .string("Sample")], grant.resourceID)
        let first = try await adapter.execute(query)
        let id = try #require(first["items"]?.arrayValue?.first?["id"])
        let detail = request("get", ["id": id, "field": .string("name")], grant.resourceID)
        _ = try await adapter.execute(detail)
        // Revoking a different account grant does not reset this session.
        await #expect(throws: AppleFailure.revoked) {
            try await adapter.execute(request("search", ["query": .string("Other")], "other-resource"))
        }
        _ = try await adapter.execute(detail)
        adapter.disconnect()
        await #expect(throws: AppleFailure.conflict) { try await adapter.execute(detail) }
        fake.access = .limited
        let second = try await adapter.execute(query)
        #expect(second["items"]?.arrayValue?.first?["id"] != id)
        fake.access = .restricted
        await #expect(throws: AppleFailure.revoked) { try await adapter.execute(query) }
        #expect(fake.prompts == 0)
    }
}
