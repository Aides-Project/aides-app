import AidesCore
import Foundation
import SwiftUI

struct ComponentSignInIdentity: Identifiable, Equatable {
    let id: UUID
    let name: String

    static func choices(_ profile: ComponentJSON?) -> [Self] {
        guard let profile, profile.flag("verifiesIdentity") else { return [] }
        var seen = Set<UUID>()
        return profile.items("identities").compactMap { row in
            guard let id = UUID(uuidString:row.fieldID), !row.fieldName.trimmed.isEmpty,
                  seen.insert(id).inserted else { return nil }
            return Self(id:id,name:row.fieldName)
        }.sorted {
            let order = $0.name.localizedStandardCompare($1.name)
            return order == .orderedSame ? $0.id.uuidString < $1.id.uuidString : order == .orderedAscending
        }
    }

    struct Mismatch: Error {}

    /// Bind only a host-issued, in-scope workspace identifier to this
    /// request. Never copy another connection's subject, token or scopes.
    static func attach(_ id: UUID?, recovery: UUID?, profile: ComponentJSON?,
                       to fields: inout [String:ComponentJSON]) -> Bool {
        guard fields["identity"] == nil, fields["reauthorizeConnection"] == nil else { return false }
        if let recovery {
            guard id == nil, fields["method"] == .string("oauth") else { return false }
            fields["reauthorizeConnection"] = .string(recovery.uuidString)
        } else if let id {
            guard fields["method"] == .string("oauth"), fields["subject"] == .string("oauth"),
                  profile?["id"] == fields["entry"], profile?["origin"] == fields["origin"],
                  profile?["declaration"] == fields["declaration"],
                  choices(profile).contains(where:{ $0.id == id }) else { return false }
            fields["identity"] = .string(id.uuidString)
        }
        return true
    }
}

struct ComponentSignInIdentityPicker: View {
    let choices: [ComponentSignInIdentity]
    @Binding var selected: UUID?

    var body: some View {
        Section {
            Picker(L10n.text("Workspace account"),selection:$selected) {
                ForEach(choices) { account in
                    Text(verbatim:account.name + " · " + String(account.id.uuidString.prefix(8)))
                        .tag(Optional(account.id))
                }
                Divider()
                Text(L10n.text("Add another account")).tag(UUID?.none)
            }.desktopSelectionControl()
            if selected != nil {
                Text(L10n.text("Sign in with the selected account. This service gets only the permissions you choose below."))
                    .desktopUIFont(.caption).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
            }
        }
    }
}
