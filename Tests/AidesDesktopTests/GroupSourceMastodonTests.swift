import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct GroupSourceMastodonTests {
    private typealias JSON = ComponentJSON
    private let workspace = UUID().uuidString, area = UUID(), installation = UUID().uuidString
    private let connection = UUID().uuidString
    private let resource = "mastodon.social.example.org.12"
    private var account: JSON {
        .object(["id":.string(connection),"entry":.string("mastodon"),"declaration":.string("mastodon"),
                 "installation":.string(installation),"method":.string("oauth"),"origin":.string(MastodonSignIn.origin),
                 "scopes":.array([.string("profile")]),"serviceOperations":.array([.string("preview")])])
    }
    private func selection() throws -> ServiceResourceSelection {
        let action = JSON.object(["id":.string("preview"), "connection":.string("mastodon"),
            "resources":.array([.string("resource")]),"execution":.object(["adapter":.string("host"),
                "profile":.object(["id":.string("mastodon")])])])
        let connector = JSON.object(["operations":.array([action]),"connections":.array([
            .object(["id":.string("mastodon"),"origin":.string(MastodonSignIn.origin)])]),
            "resources":.array([.object(["id":.string("resource"),"type":.string("resource")])])])
        return try #require(ServiceResourceSelection(connector:connector,entry:"mastodon",installation:installation))
    }
    private func directory(_ active: Bool) -> JSON {
        .object(["revision":.number(7),"workspaceID":.string(workspace),"areaEnabled":.bool(true),
                 "installations":.array([]),"connections":.array([account]),"accountAccess":.object([
                    connection:.object(["status":.string(active ? "active" : "paused")])])])
    }
    private var receipt: JSON {
        .object(["workspaceID":.string(workspace),"revision":.number(7),"area":.string(area.uuidString),
                 "connection":.string(connection),"installation":.string(installation),"resource":.string(resource)])
    }

    @Test func selectorDisappearsOnSwitchPauseAndInvalidation() async throws {
        let service = try selection()
        @MainActor final class Session { var active = true }
        let session = Session()
        let client = ComponentClient(area:area) { [self] input in
            guard let use = input["mastodonChoice"] else { return directory(session.active) }
            #expect(use == .string("display"))
            #expect(input["connection"] == .string(connection))
            return receipt
        }
        await client.refresh(force:true)
        let choice = try await MastodonResourceChoice.fetch(client:client,revision:7,service:service,account:account)
        let visible = choice.current(client:client,selected:account)
        #expect(visible == resource)
        let binding = JSON.object(["entry":.string("mastodon"),"installation":.string(installation),
            "connection":.string(connection),"operations":.array([.string("preview")]),"resources":.array([.string(resource)])])
        #expect(service.valid(binding,account:account,mastodonResource:visible))
        #expect(!service.valid(binding,account:account))
        #expect(!service.valid(binding,account:account,mastodonResource:resource + "2"))
        let other = UUID().uuidString
        #expect(choice.current(client:client,selected:account.updating("id",.string(other))) == nil)
        #expect(service.switching(binding,to:other).strings("resources").isEmpty)
        session.active = false
        await client.refresh(force:true)
        #expect(choice.current(client:client,selected:account) == nil)
        client.invalidate()
        session.active = true
        await client.refresh(force:true)
        #expect(choice.current(client:client,selected:account) == nil)
    }

    @Test func rejectStaleReceiptsAndNeverAcceptAFreeformSubject() async throws {
        let service = try selection()
        for key in ["workspaceID","area","connection","installation","revision","subject","resource"] {
            let client = ComponentClient(area:area) { [self] fields in
                fields["mastodonChoice"] == nil ? directory(true) : receipt.updating(key,.string(UUID().uuidString))
            }
            await client.refresh(force:true)
            let choice = try? await MastodonResourceChoice.fetch(client:client,revision:7,service:service,account:account)
            #expect(choice == nil)
        }
        for invalid in ["mastodon.", "mastodon.social.example.org.012", "mastodon.social.example.org:12",
                        "mastodon.127.0.0.1.1","mastodon.social.example.org:443.123","mastodon.social.example.org.0"] {
            #expect(!service.validID(invalid))
        }
    }
}
