import AidesCore
import SwiftUI

/// A host service declaration, independent of the package's name and ID.
/// A token is entered only in the secure field, never in the account draft.
enum NotionConnection {
    static let declaration = "notion"
    static let origin = "https://api.notion.com"
    static let required = "content.read"
    static let permissions = [required, "content.insert", "content.update"]

    static func matches(entry: String, choices: [ComponentJSON]) -> Bool {
        entry == declaration && choices.count == 1 && choices[0].fieldID == declaration &&
            choices[0].text("origin") == origin
    }

    static func matches(_ account: ComponentJSON) -> Bool {
        account.text("entry") == declaration && account.text("declaration") == declaration &&
            account.text("origin") == origin && account.text("method") == "token" &&
            !account.fieldID.isEmpty && allows(account.strings("scopes"))
    }

    static func allows(_ scopes: [String]) -> Bool {
        let selected = Set(scopes)
        return selected.contains(required) && selected.count == scopes.count && selected.isSubset(of: permissions)
    }

    static func validID(_ id: String) -> Bool {
        UUID(uuidString: id)?.uuidString.lowercased() == id
    }

    static func validToken(_ value: String) -> Bool {
        ManualConnectionPolicy.validSecret(value, declaration:declaration, subject:"")
    }

    static func label(_ scope: String) -> String {
        switch scope {
        case required: L10n.text("Read selected Notion content")
        case "content.insert": L10n.text("Create pages and records or append blocks")
        case "content.update": L10n.text("Edit individual blocks and record properties")
        default: scope
        }
    }
}

struct ComponentNotionAccount: View {
    let replacing: ComponentJSON?
    @Binding var draft: ComponentAccountDraft
    @Binding var secret: String
    var replacementLabel: String? = nil

    var body: some View {
        Section {
            VStack(alignment: .leading, spacing: 6) {
                Text(L10n.text("Notion internal connection")).desktopUIFont(.headline)
                Text(verbatim: NotionConnection.origin).desktopUIFont(.callout).textSelection(.enabled)
            }
            if let replacing {
                NativePanelFact(L10n.text("Account", id: "componentNotionAccount.account"), replacementLabel ?? replacing.fieldName)
                DisclosureGroup(L10n.text("Account ID")) {
                    Text(verbatim: replacing.fieldID).desktopUIFont(.caption).textSelection(.enabled)
                }
                Text(L10n.text("Use the same account and keep or reduce its scopes. Review bindings in every Area before using them again."))
                    .desktopUIFont(.callout)
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    Text(L10n.text("Ask a workspace owner to create an internal connection with Read content. Aides rejects personal tokens."))
                        .desktopUIFont(.callout).fixedSize(horizontal:false,vertical:true)
                    if let url = URL(string:"https://app.notion.com/developers/connections") {
                        Link(L10n.text("Manage Notion connections"), destination:url).desktopLink()
                    }
                    Text(L10n.text("In Content access, share only the page or database you need. Notion also shares its child pages. Each Area still needs a separate selection."))
                        .desktopUIFont(.callout).fixedSize(horizontal:false,vertical:true)
                }
                DesktopEditableField(L10n.text("Account name"), text: $draft.name, kind: .name)
                VStack(alignment: .leading, spacing: 6) {
                    DesktopEditableField(L10n.text("Notion workspace ID"), text: $draft.subject)
                        .onChange(of: draft.subject) { secret = "" }
                    Text(L10n.text("Use lowercase UUIDs with hyphens. The host checks the workspace when you use the connection."))
                        .desktopUIFont(.caption)
                        .foregroundStyle(!draft.subject.isEmpty && !NotionConnection.validID(draft.subject.trimmed)
                            ? AnyShapeStyle(DesktopWarning()) : AnyShapeStyle(DesktopSecondary()))
                }
            }
            VStack(alignment: .leading, spacing: 6) {
                DesktopEditableField(L10n.text("Internal connection token"), text: $secret, secure: true)
                if !secret.isEmpty && !NotionConnection.validToken(secret) {
                    Text(L10n.text("Check the token for spaces or extra characters."))
                        .desktopUIFont(.caption).foregroundStyle(DesktopWarning())
                }
            }
        }
        Section {
            ForEach(NotionConnection.permissions.filter { replacing?.strings("scopes").contains($0) ?? true }, id: \.self) { scope in
                Toggle(NotionConnection.label(scope), isOn: Binding(get: { draft.scopes.contains(scope) }, set: { enabled in
                    var selected = Set(draft.scopes)
                    if enabled { selected.insert(scope) } else { selected.remove(scope) }
                    draft.scopeText = NotionConnection.permissions.filter(selected.contains).joined(separator: ", ")
                })).toggleStyle(.switch).disabled(scope == NotionConnection.required).help(scope)
            }
            Text(L10n.text("Enable Insert content in Notion to create items, or Update content to edit them. Aides cannot expand the connection’s permissions."))
                .desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
        } header: {
            DesktopSectionHeader(L10n.text("Account permissions"))
        }
    }
}
