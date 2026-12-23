import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor struct ComponentAccountManagementTests {
    let workspace = UUID()
    let connection = UUID()
    let installation = UUID()
    let revision = 7

    private var github: ComponentJSON {
        .object(["id": .string(connection.uuidString), "origin": .string("https://api.github.com"),
                 "name": .string("Demo"), "installation": .string(installation.uuidString), "entry": .string("repository")])
    }

    private func catalog(_ account: ComponentJSON, at version: Int = 7) -> ComponentJSON {
        .object(["workspaceID": .string(workspace.uuidString), "revision": .number(Double(version)),
                 "installations": .array([]), "connections": .array([account])])
    }

    @Test func currentHostRequiresSameWorkspaceAndRevision() {
        typealias Access = ComponentManagedAccounts.Access
        let current = ComponentJSON.object(["revision": .number(7), "workspaceAccounts": .bool(true)])
        func capability(_ reply: ComponentJSON, _ id: UUID?) -> Access {
            Access.resolve(reply, revision: revision, workspace: id, catalog: catalog(github))
        }
        #expect(capability(current, workspace) == .workspace(workspace))
        #expect(capability(current, nil) == .unavailable)
        #expect(capability(current, UUID()) == .unavailable)
        #expect(capability(current.updating("revision", .number(8)), workspace) == .unavailable)
        #expect(capability(current.updating("workspaceAccounts", .string("true")), workspace) == .unavailable)
        #expect(capability(current.updating("workspaceAccounts", nil), nil) == .legacy)
    }

    @Test func checkIsLocalUntilRequestedAndRotationHasNoMutableTarget() async throws {
        let old = github
        let changedID = UUID()
        let next = old.updating("id", .string(changedID.uuidString))
        var actions = [String]()
        var rotated = false
        let client = ComponentClient(area: nil) { payload in
            let action = try #require(payload["action"]?.stringValue)
            if action == "catalog" { return self.catalog(rotated ? next : old, at: rotated ? 8 : 7) }
            actions.append(action)
            #expect(payload["connection"] == old["id"])
            #expect(payload["workspaceID"] == .string(self.workspace.uuidString))
            #expect(payload["revision"] == .number(7))
            var allowed: Set<String> = ["action", "workspaceID", "connection", "revision"]
            if action == "probeAccount" {
                allowed.insert("hostCapabilities")
                #expect(payload["hostCapabilities"] == HostCapability.advertisement)
            }
            if action == "rotateAccount" {
                allowed.formUnion(["secret", "hostCapabilities"])
                #expect(payload["secret"] == .string("synthetic"))
            }
            #expect(Set(payload.keys) == allowed)
            switch action {
            case "accountStatus": return .object(["status": .string("connected"), "canRotate": .bool(true)])
            case "probeAccount": return .object(["status": .string("verified")])
            case "rotateAccount":
                rotated = true
                return .object(["connection": .string(changedID.uuidString)])
            default: throw ServerError.invalidResponse
            }
        }
        await client.refresh()
        let review = try await client.accountReview(old, workspace: workspace, at: revision)
        #expect(review.status == .connected && review.allowsReplacement && review.legacyHTTP)
        #expect(actions == ["accountStatus"])
        #expect(try await client.testCredential(review) == .verified)
        for token in ["", "a\nb", "bad\u{0}", "  ", String(repeating: "x", count: 8193)] {
            await #expect(throws: ServerError.self) { try await client.replaceHTTPToken(token, review: review) }
        }
        try await client.replaceHTTPToken("synthetic", review: review)
        #expect(client.connections == [next])
        #expect(client.catalog?.prettyJSON.contains("synthetic") == false)
        await #expect(throws: ServerError.self) { try await client.replaceHTTPToken("synthetic", review: review) }
        await #expect(throws: ServerError.self) { try await client.testCredential(review) }
        #expect(actions == ["accountStatus", "probeAccount", "rotateAccount"])
    }

    @Test func cannotSubmitUnexpectedOrUnsupportedAccounts() async throws {
        let valid = github
        let aliased = valid.updating("origin", .string("https://graph.microsoft.com."))
        let gmail = valid.updating("entry", .string("gmail"))
        let oauth = valid.updating("method", .string("oauth"))
        let modern = valid.updating("method", .string("token"))
        let unexpected = valid.updating("declaration", .string("demo"))
        let blocked = valid.updating("entry", .string("denied"))
        for account in [aliased, gmail, oauth, modern, unexpected, blocked] {
            let client = ComponentClient(area: nil) { command in
                if command["action"] == .string("catalog") { return self.catalog(account) }
                #expect(command["action"] == .string("accountStatus"))
                return .object(["status": .string("expired"), "canRotate": .bool(account != blocked)])
            }
            await client.refresh()
            let review = try await client.accountReview(account, workspace: workspace, at: revision)
            #expect(review.allowsReplacement == (account == modern))
            await #expect(throws: ServerError.self) { try await client.testCredential(review) }
            await #expect(throws: ServerError.self) { try await client.replaceHTTPToken("synthetic", review: review) }
        }
    }

    @Test func probeCannotReturnProviderContentOrRetryAndDisconnectUsesReviewedScope() async throws {
        let account = github.updating("method", .string("token"))
        var replies = ComponentAccountReview.Result.allCases.map(\.rawValue) + ["untrusted"]
        var disconnects = 0
        let client = ComponentClient(area: nil) { command in
            switch command["action"] {
            case .string("catalog"): return self.catalog(account)
            case .string("accountStatus"): return .object(["status": .string("connected"), "canRotate": .bool(true)])
            case .string("probeAccount"):
                let raw = replies.removeFirst()
                return .object(["status": .string(raw), "details": .string("untrusted")])
            case .string("disconnect"):
                #expect(command["workspaceID"] == .string(self.workspace.uuidString))
                #expect(command["connection"] == account["id"])
                disconnects += 1
                return .object(["local": .string("disconnected")])
            default: throw ServerError.invalidResponse
            }
        }
        await client.refresh()
        let review = try await client.accountReview(account, workspace: workspace, at: revision)
        for expected in ComponentAccountReview.Result.allCases {
            let actual = try await client.testCredential(review)
            #expect(actual == expected && !actual.message.contains("untrusted"))
        }
        await #expect(throws: ServerError.self) { try await client.testCredential(review) }
        #expect(replies.isEmpty)
        await #expect(throws: ServerError.self) { try await client.accountReview(account, workspace: UUID(), at: revision) }
        await #expect(throws: ServerError.self) { try await client.disconnectAccount(account, at: revision, workspace: UUID()) }
        _ = try await client.disconnectAccount(account, at: revision, workspace: workspace)
        #expect(disconnects == 1)
    }
}
