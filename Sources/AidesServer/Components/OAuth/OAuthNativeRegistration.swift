import Foundation

extension OAuthServiceProfile {
    /// These services return code and state on a provider-specific redirect.
    /// Reject an unexpected issuer as well as mismatched state. The issuer
    /// itself remains pinned in the signed identity and registration digest.
    var callbackIssuer: String? {
        native && ["linear","dropbox","todoist"].contains(id) ? nil : issuer
    }

    /// Narrow exceptions for signed native clients. The signature alone cannot
    /// point a dedicated identity RPC at a different token issuer, or pair a
    /// local permission with a more powerful remote scope.
    func validateNativeRegistration() throws {
        guard native else { return }
        let allowed: [String:String]
        let denied = ComponentAdapterError.denied
        switch id {
        case "linear":
            guard component == id, issuer == "https://linear.app", origin == "https://api.linear.app",
                  authorizationURL == issuer + "/oauth/authorize", tokenURL == origin + "/oauth/token",
                  revocationURL == origin + "/oauth/revoke", apiRoot == "/graphql",
                  identityPath == apiRoot, identityField == "id", refreshPolicy == .rotate
            else { throw denied }
            allowed = ["read":"read","issues":"issues:create","comments":"comments:create"]
        case "dropbox":
            guard component == id, issuer == "https://www.dropbox.com", origin == "https://api.dropboxapi.com",
                  authorizationURL == issuer + "/oauth2/authorize", tokenURL == origin + "/oauth2/token",
                  revocationURL == origin + "/2/auth/token/revoke", apiRoot == "/2",
                  identityPath == "/2/users/get_current_account", identityField == "account_id",
                  refreshPolicy == .retainIfOmitted else { throw denied }
            let names = ["account_info.read","files.metadata.read","files.content.read","files.content.write"]
            allowed = Dictionary(uniqueKeysWithValues:names.map { ($0,$0) })
        case "todoist":
            guard component == id, issuer == "https://app.todoist.com", origin == "https://api.todoist.com",
                  authorizationURL == issuer + "/oauth/authorize", tokenURL == origin + "/oauth/access_token",
                  revocationURL == origin + "/api/v1/revoke", apiRoot == "/api/v1",
                  identityPath == "/api/v1/user", identityField == "id", refreshPolicy == .rotate
            else { throw denied }
            allowed = ["read":"data:read","add":"task:add","write":"data:read_write"]
        default:
            // Standard GET identity and issuer-bearing callbacks only.
            return
        }
        guard scopes.allSatisfy({ allowed[$0.key] == $0.value }) else { throw denied }
    }
}
