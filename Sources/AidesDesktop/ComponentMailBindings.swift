import AidesCore
import SwiftUI

extension ComponentMailProfile {
    static func connector(entry: String, choices: [ComponentJSON]) -> Self? {
        guard choices.count == 1, let profile = Self(rawValue:entry),
              choices[0].fieldID == entry, choices[0].text("origin") == profile.origin else { return nil }
        return profile
    }

    func accounts(in rows: [ComponentJSON], installation: String) -> [ComponentJSON] {
        rows.filter { $0.text("installation") == installation && Self.account($0) == self }
    }

    /// Account scopes are a ceiling. Choosing an account never selects any
    /// operations. The host checks every request and attachment independently.
    func permitted(_ operations: [ComponentJSON], account: ComponentJSON?) -> Set<String> {
        guard let account, Self.account(account) == self else { return [] }
        let scopes = Set(account.strings("scopes"))
        var result = InboxAccount.authorized(Set(operations.map(\.fieldID)),scopes:Array(scopes))
        if !scopes.contains("mail.draft") { result.remove("send") }
        return result
    }

    @MainActor @ViewBuilder var managePassword: some View {
        if preset, let url = URL(string:"https://account.apple.com/") {
            Link(L10n.text("Manage app-specific passwords"), destination:url).desktopLink()
        }
    }
}

extension BindingDraft {
    /// Re-selecting the same alias on another account must not silently
    /// transfer authority to old attachments, outputs or model actions.
    mutating func selectMailAccount(_ id: String, files: inout ComponentFileChoices) {
        guard value.text("connection") != id else { return }
        files = ComponentFileChoices()
        files.removed = Set(value["fileSelections"]?.objectValue?.keys.map { $0 } ?? [])
        value = value.updating("connection", id.isEmpty ? nil : .string(id))
            .updating("operations",.array([])).updating("eligible",.bool(false))
    }
}

extension ComponentJSON {
    var disconnectSummary: String {
        let note: String
        if ComponentMailProfile.account(self) != nil {
            note = L10n.text("This removes only this connection across all Areas. Other connections stay active. Revoke its app-specific password separately with the provider.")
        } else if MicrosoftGrant(self) != nil {
            note = L10n.text("This connection will stop working in every Area.") + " " + MicrosoftGrant.notice
        } else if text("method") == "oauth" {
            note = L10n.text("This disconnects all Areas. Aides will also request revocation if the provider supports it.")
        } else {
            note = L10n.text("This disconnects all Areas. Revoke the credential separately with the provider.")
        }
        return [fieldName,accountDetail,fieldID,note].joined(separator:"\n")
    }
}

extension ComponentClient {
    func disconnectAccount(_ account: ComponentJSON, at revision: Int, workspace: UUID? = nil) async throws -> ComponentJSON {
        guard connections.contains(account) else { throw ServerError.invalidResponse }
        var fields: Payload = ["connection": .string(account.fieldID)]
        if let workspace {
            guard let id = catalog?["workspaceID"]?.stringValue, UUID(uuidString: id) == workspace else {
                throw ServerError.invalidResponse
            }
            fields["workspaceID"] = .string(id)
        }
        return try await change("disconnect", fields, at: revision)
    }
}

/// A host disconnect and a provider revocation have independent outcomes.
/// Never follow a management URL supplied by a component or an IMAP server.
struct MailDisconnectReceipt {
    enum Status { case accepted, unconfirmed, unsupported, appPassword }
    let label: String
    let status: Status
    let links: [(name:String,url:URL)]

    init?(account:ComponentJSON, result:ComponentJSON) {
        guard result.text("local") == "disconnected" else { return nil }
        var destinations = [(String,String)]()
        let provider: String
        if let mail = ComponentMailProfile.account(account) {
            provider = mail.title
            status = .appPassword
            if mail.preset { destinations = [(L10n.text("Manage app-specific passwords"),"https://account.apple.com/")] }
        } else {
            guard account.text("method") == "oauth", account["entry"] == account["declaration"] else { return nil }
            switch (account.text("declaration"),account.text("origin")) {
            case ("fastmail",MailOAuthProvider.fastmail.origin):
                provider = "Fastmail"
                destinations = [(L10n.text("Manage account access"),"https://app.fastmail.com/settings/security/general?sessionpicker=1")]
            case ("outlook",_), ("onedrive",_):
                guard let service = MicrosoftGrant(account) else { return nil }
                provider = service.title
                destinations = MicrosoftGrant.destinations
            case ("gmail","https://gmail.googleapis.com"), ("gmailagent","https://gmailmcp.googleapis.com"):
                provider = "Gmail"
                destinations = [(L10n.text("Manage account access"),"https://myaccount.google.com/connections")]
            default: return nil
            }
            switch result.text("provider") {
            case "accepted": status = .accepted
            case "unsupported": status = .unsupported
            default: status = .unconfirmed
            }
        }
        label = account.fieldName + " · " + provider + " · " + String(account.fieldID.prefix(8))
        links = status == .accepted ? [] : destinations.compactMap { name,address in
            URL(string:address).map { (name,$0) }
        }
    }

    var message: String {
        switch status {
        case .accepted: L10n.text("The provider accepted the revocation request.")
        case .unsupported: L10n.text("Automatic revocation is unavailable. Revoke access in your account settings.")
        case .unconfirmed: L10n.text("The provider did not confirm revocation. Review access in your account settings.")
        case .appPassword: L10n.text("Revoke this app-specific password in your provider’s account settings.")
        }
    }
}

extension GmailAgentPermissions {
    enum Operation: String, CaseIterable {
        case find, extract, change, trash, draft, send, reply, forward

        var title: LocalizedText {
            switch self {
            case .find: "Find matching Gmail messages"
            case .extract: "Read an approved excerpt"
            case .change: "Organize Gmail messages"
            case .trash: "Move Gmail messages to Trash"
            case .draft: "Create a Gmail draft for review"
            case .send: "Send a reviewed Gmail draft"
            case .reply: "Reply to the selected Gmail message"
            case .forward: "Forward the selected Gmail message"
            }
        }

        var required: Set<String> {
            switch self {
            case .find: []
            case .extract: ["mail.body"]
            case .change: ["mail.organize"]
            case .trash: ["mail.trash"]
            case .draft: ["mail.draft"]
            case .send: ["mail.draft", "mail.send"]
            case .reply: ["mail.draft", "mail.send", "mail.body"]
            case .forward: ["mail.draft", "mail.send", "mail.body", "mail.forward", "mail.attachment"]
            }
        }

        func accepts(_ operation: ComponentJSON) -> Bool {
            let action: String
            switch self {
            case .find, .extract: action = "read"
            case .change, .trash: action = "update"
            case .draft: action = "create"
            case .send, .reply, .forward: action = "send"
            }
            return MailWidgetCounter.isService(operation, provider: entry, action: action, caller: "agent") &&
                Set(operation.strings("effects")) == [action == "send" ? "create" : action, "outbound"]
        }
    }

    /// Check the actual route as well as its ID. Provider labels and matching
    /// account names never identify the approved service or installation.
    static func permitted(_ connector: ComponentJSON?, account: ComponentJSON?, installation: String) -> Set<String> {
        guard let account, matches(account, installation: installation),
              matches(ComponentAccountDraft.declarations(connector)),
              validSelection(account.strings("scopes")) else { return [] }
        let grants = Set(account.strings("scopes"))
        return Set((connector?.items("operations") ?? []).compactMap { row in
            guard let operation = Operation(rawValue: row.fieldID), operation.accepts(row),
                  operation.required.isSubset(of: grants) else { return nil }
            return row.fieldID
        })
    }

    static func permissionLabel(_ row: ComponentJSON) -> String {
        guard let operation = Operation(rawValue: row.fieldID), operation.accepts(row) else {
            return L10n.text("Unavailable")
        }
        let impact = ComponentImpact.labels(row.strings("effects"))
        return ([L10n.text(operation.title)] + impact).joined(separator: " · ")
    }
}
