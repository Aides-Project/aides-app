import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct ComponentServicePresentationTests {
    @Test func inboxAndWidgetNeverShowProviderDiagnosticsOrInventAnEmptyMailbox() throws {
        for state in [ExternalServiceState.rateLimited, .expired, .unavailable, .offline, .partial, .noResources,
                      .insufficientPermissions, .unknownResult, .intervention] {
            let result = ComponentJSON.object(["status": .string(state.rawValue), "reason": .string("private text")])
            #expect(ExternalServiceState.notice(result) == state)
            #expect(InboxAccount.notice(for: result) == state.message)
        }
        for raw in ["adminConsentRequired", "organizationPolicy", "private text"] {
            let result = ComponentJSON.object(["status": .string(raw)])
            #expect(ExternalServiceState.notice(result) == nil)
            #expect(InboxAccount.notice(for: result) == L10n.text("Operation unavailable."))
        }
        #expect(InboxAccount.notice(for: .object(["status": .string("empty")])) == nil)
    }

    @Test func emptyReferencePickersNeverInviteCredentialEntry() throws {
        for kind in ["account", "credential", "connection", "resource"] {
            let message = try #require(ComponentConfiguration.missingReference(format:kind,choices:[]))
            #expect(!message.contains("token") && !message.contains("password"))
            #expect(ComponentConfiguration.missingReference(format:kind,choices:[.object([:])]) == nil)
        }
        #expect(ComponentConfiguration.missingReference(format:"resource",choices:[]) == ExternalServiceState.noResources.message)
        #expect(ComponentConfiguration.missingReference(format:"dataset",choices:[]) == nil)
    }

    @Test func errorsAreRedactedAndIndependentSourcesRemainVisible() async throws {
        let page = try ComponentPage(.object([
            "title": .string("Demo"),
            "layout": .array([.object(["type": .string("text"), "text": .string("Example")])]),
            "dataSources": .array(["One", "Two", "Three", "Four"].map {
                .object(["id": .string($0), "operation": .string("read")])
            })
        ]))
        let batch = try await PageReadBatch.load(page, fields: .null, accountBound: true, invoke: { source in
            switch source.fieldID {
            case "One": throw ServerError.response(status: 429, message: "private text")
            case "Two": throw ServerError.response(status: 500, message: "private text")
            case "Three": throw URLError(.serverCertificateUntrusted)
            default: return .object(["data": .number(5)])
            }
        }, accept: { _ in true }, purge: { _ in })
        #expect(batch.data == ["Four": .number(5)])
        #expect(batch.failures.count == 3)
        #expect(batch.failures.first?.contains(ExternalServiceState.rateLimited.message) == true)
        #expect(batch.failures.allSatisfy { !$0.contains("private text") && !$0.contains("NSURLErrorDomain") })
    }
}
