#if DEBUG
import AidesCore
import SwiftUI
import Testing
@testable import AidesDesktop

@MainActor
struct CredentialPermissionDisplayTests {
    private func form(_ offered: [String], method: String = "token", replacing: [String]? = nil) -> CloudflareAccountForm {
        var draft = ComponentAccountDraft()
        draft.selectCloudflareMethod(method)
        let row = replacing.map { values in
            ComponentJSON.object(["scopes": .array(values.map(ComponentJSON.string))])
        }
        return CloudflareAccountForm(replacing: row, recovery: false, offered: offered, availability: "available",
                                     draft: .constant(draft), secret: .constant(""))
    }

    @Test func cloudflareShowsChangesAndRestrictsReplacementToExistingScopes() {
        #expect(form([]).permissionOptions == CloudflareConnection.permissions)
        #expect(form([], replacing: ["dns.write", "zone.read", "cache.purge", "dns.read"]).permissionOptions ==
                ["zone.read", "dns.read", "dns.write", "cache.purge"])
        #expect(form([], replacing: ["zone.read"]).permissionOptions == ["zone.read"])
    }

    @Test func cloudflareOAuthReflectsTheVerifiedSubsetAndActualProviderCodes() {
        let minimum = ["zone.read", "account.read"]
        for invalid in [[], ["zone.read"], minimum + ["dns.write"], minimum + ["zone.read"]] {
            #expect(form(invalid).methods.first { $0.value == "oauth" }?.disabled == true)
        }
        let limited = form(minimum, method: "oauth")
        #expect(limited.methods.first { $0.value == "oauth" }?.disabled == false)
        #expect(limited.permissionOptions == minimum)
        #expect(CloudflareConnection.external(limited.draft.scopes) == ["zone.read", "account-settings.read", "offline_access"])
        let optional = form(minimum + ["dns.read"], method: "oauth")
        #expect(optional.permissionOptions.contains("dns.read"))
        #expect(!CloudflareConnection.external(optional.draft.scopes).contains("dns.read"))
        #expect(CloudflareConnection.external(optional.draft.scopes + ["dns.read"]).contains("dns.read"))
    }
}
#endif
