import AidesCore
import Foundation

/// The public PKCE client speaks only to this compiled, independently reviewed
/// issuer. The issuer owns upstream confidential exchanges, never API calls.
enum GroupOAuthRelay {
    typealias Product = ReviewedRelay.Product

    static var installed: [OAuthProvider] {
        ReviewedRelay.installed.compactMap { try? profile($0) }
    }

    static func profile(_ row: ReviewedRelay) throws -> OAuthProvider {
        guard row.current() else { throw ComponentAdapterError.denied }
        let product = row.product, id = product.rawValue
        let review = try EcosystemOAuthReview(family:.relay,component:product.component,
            repositoryID:row.repositoryID,scopeMap:row.scopeMap,requiredScopes:row.requiredScopes,
            reviewID:row.reviewID,endpoint:row.endpoint,expiresAt:row.expires)
        return try OAuthProvider(id:id,origin:product.origin,declaration:id,
            authorize:row.issuer + "/authorize",token:row.issuer + "/token",revoke:row.issuer + "/revoke",
            issuer:row.issuer,client:.registered(row.clientID),scopes:Set(row.scopeMap.keys),
            ecosystem:review,requested:{ selected in
                guard row.current(), product != .miro || selected == Set(row.scopeMap.keys)
                else { throw ComponentAdapterError.denied }
                return try review.requested(selected)
            },granted:{ reply,requested in
                try validate(reply,requested:requested,row:row)
                return requested
            },verify:{ proof in
                try await identity(proof,row:row)
            })
    }

    static func validate(_ reply: CJ, requested: Set<String>, row: ReviewedRelay) throws {
        guard row.current(), reply["iss"]?.stringValue?.utf8.elementsEqual(row.issuer.utf8) == true,
              reply["aud"]?.stringValue?.utf8.elementsEqual(row.clientID.utf8) == true,
              let parts = reply["scope"]?.stringValue?.components(separatedBy:" "),
              parts.count == requested.count, Set(parts) == requested,
              reply["token_type"] == .string("Bearer"),
              let ttl = reply["expires_in"]?.intValue, (1...86_400).contains(ttl),
              let access = reply["access_token"]?.stringValue,
              access.wholeMatch(of:#/[A-Za-z0-9._~+/-]+=*/#) != nil
        else { throw ComponentAdapterError.denied }
        var keys: Set<String> = ["iss","aud","scope","token_type","expires_in","access_token"]
        if row.product != .shopify {
            guard let refresh = reply["refresh_token"]?.stringValue,
                  refresh.wholeMatch(of:/[A-Za-z0-9_-]{43}/) != nil else { throw ComponentAdapterError.denied }
            keys.insert("refresh_token")
        }
        switch row.product {
        case .miro, .polar, .shopify: keys.insert("sub")
        default: break
        }
        guard let body = reply.objectValue, Set(body.keys) == keys else { throw ComponentAdapterError.denied }
    }

    static func identity(_ proof: OAuthProof, row: ReviewedRelay) async throws -> String {
        try await proof.check()
        let path: String
        switch row.product {
        case .jira, .confluence: path = "/me"
        case .feishu, .lark: path = "/open-apis/authen/v1/user_info"
        case .asana: path = "/api/1.0/users/me"
        case .miro, .polar, .shopify:
            return try subject(row,document:proof.response)
        }
        let endpoint = try ServiceEndpoint(official:row.product.origin + path)
        let reply = try await proof.transport.send(endpoint,url:endpoint.url(),method:"GET",
            headers:["Authorization":"Bearer " + proof.access,"Accept":"application/json"],
            limit:65_536,timeout:15,beforeWrite:proof.check)
        try await proof.check()
        guard reply.status == 200 else {
            if [401,403].contains(reply.status) { throw ComponentAdapterError.denied }
            throw ComponentAdapterError.unavailable
        }
        guard OAuthStandardService.isJSON(reply),
              let document = try? ComponentJSONDocument.decode(reply.body,path:"identity",maxDepth:16)
        else { throw ComponentAdapterError.denied }
        return try subject(row,document:document)
    }

    /// The OAuth coordinator checks this identity against the vault on every
    /// refresh. Never infer a shared tenant, account or site from a display name.
    static func subject(_ row: ReviewedRelay, document: CJ) throws -> String {
        guard row.current(), document["error"] == nil, document["errors"] == nil
        else { throw ComponentAdapterError.denied }
        switch row.product {
        case .asana:
            guard let user = document["data"]?["gid"]?.stringValue,
                  user.wholeMatch(of:/[1-9][0-9]{0,23}/) != nil else { throw ComponentAdapterError.denied }
            return user
        case .jira, .confluence:
            // Multi-site grants need a separate accessible-resources check at
            // each operation. An Atlassian account is not a site selection.
            guard let user = document["account_id"]?.stringValue,
                  user.wholeMatch(of:/[A-Za-z0-9_-][A-Za-z0-9_:-]{0,127}/) != nil
            else { throw ComponentAdapterError.denied }
            return user
        case .feishu, .lark:
            guard document["code"]?.intValue == 0, let data = document["data"],
                  let tenant = data["tenant_key"]?.stringValue, let user = data["open_id"]?.stringValue,
                  tenant.wholeMatch(of:/[A-Za-z0-9_-]{1,128}/) != nil,
                  user.wholeMatch(of:/ou_[A-Za-z0-9_-]{1,128}/) != nil
            else { throw ComponentAdapterError.denied }
            return tenant + ":" + user
        case .miro:
            guard let pair = document["sub"]?.stringValue,
                  pair.wholeMatch(of:/[1-9][0-9]{0,23}:[1-9][0-9]{0,23}/) != nil
            else { throw ComponentAdapterError.denied }
            return pair
        case .polar:
            // One anonymous grant chain. Do not request profile data or
            // correlate separate sign-ins using jti, email or a user label.
            guard let opaque = document["sub"]?.stringValue,
                  opaque.wholeMatch(of:/polar-[A-Za-z0-9_-]{43}/) != nil else { throw ComponentAdapterError.denied }
            return opaque
        case .shopify:
            guard let endpoint = row.endpoint, let host = URL(string:endpoint)?.host,
                  let pair = document["sub"]?.stringValue, pair.utf8.starts(with:(host + ":").utf8),
                  String(pair.dropFirst(host.count+1)).wholeMatch(of:/[1-9][0-9]{0,18}/) != nil
            else { throw ComponentAdapterError.denied }
            return pair
        }
    }
}
