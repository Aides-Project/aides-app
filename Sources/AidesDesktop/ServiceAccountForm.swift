import AidesCore
import Foundation
import SwiftUI

extension ComponentServiceSource {
    var needsLogin: Bool { isBot || requiresNextcloudLogin || ["wordpress","zotero","toggl","stripe","trello","sentry"].contains(id) }

    static func validInstance(_ address: String) -> Bool {
        guard address.utf8.count <= 2048, ReviewedAccountConsent.https(address),
              let url = URLComponents(string:address), let host = url.host?.lowercased(),
              !host.hasSuffix(".invalid"), !reserves(address),
              !ComponentOAuthService.required(entry:"",declaration:"",origin:address) else { return false }
        let segments = url.path.split(separator:"/")
        return !["api","wp-json"].contains(segments.last?.lowercased() ?? "") &&
            segments.allSatisfy { $0 != "." && $0 != ".." && $0.wholeMatch(of:/[A-Za-z0-9._~-]{1,128}/) != nil }
    }
}

extension ComponentAccountDraft {
    /// Sensitive values are never copied into an account or a binding draft.
    /// Non-identifying UUIDs belong to one new connection only. A rotation
    /// intentionally omits both the original subject and its network grant.
    mutating func prepareService(_ source: ComponentServiceSource) {
        declaration = source.id
        method = source.method
        if method != "oauth", !source.needsLogin, subject.isEmpty { subject = UUID().uuidString }
    }

    // Show prerequisites without silently authorizing another permission.
    func missingServiceScopes(_ entry: String) -> [String] {
        guard !scopes.isEmpty else { return [] }
        let required: Set<String>
        switch entry {
        case "discord", "telegram", "stripe", "trello":
            guard let source = ComponentServiceSource.source(entry) else { return [] }
            return source.missingTokenScopes(Set(scopes)).sorted()
        case "asana":
            required = Set(["users.read", "workspaces.read", "projects.read", "tasks.read"])
                .union(scopes.contains("stories.write") ? ["stories.read"] : [])
        case "airtable": required = scopes.contains("write") ? ["schema","read"] : ["schema"]
        case "airtableagent": required = ["schema","read"]
        case "zoom":
            required = Set(scopes).isDisjoint(with:["create","update","cancel"]) ? ["identity"] : ["identity","read"]
        case "zoomagent": required = ["search"]
        case "todoist","linear","miro","blogger","jira","hubspot": required = ["read"]
        case "mastodon": required = scopes.contains("save") ? ["profile","timeline"] : ["profile"]
        case "confluence": required = ["read","tree","space"]
        case "feishu", "lark":
            var prerequisites: Set<String> = ["folder.read"]
            if scopes.contains("docs.write") { prerequisites.insert("docs.read") }
            if !Set(scopes).isDisjoint(with:["base.create","base.update"]) { prerequisites.insert("base.read") }
            required = prerequisites
        case "xero": required = ["invoices.read"]
        case "immich": required = ["albums.read"]
        case "dropbox": required = ["account_info.read","files.metadata.read"]
        case "raindrop": required = ["bookmarks.read"]
        case "zotero": required = ["library.read"]
        case "homeassistant": required = ["assist.read"]
        case "wordpress": required = ["posts.read"]
        case "reader","paperless": required = ["documents.read"]
        case "readwise": required = ["highlights.read"]
        default:
            required = ReviewedAccountConsent.family(entry) != nil && scopes.contains("write") ? ["read"] : []
        }
        return required.subtracting(scopes).sorted()
    }

    func serviceFields(installation: String, entry: String, choices: [ComponentJSON],
                       replacing: ComponentJSON?, manualScopes: [String], profile: ComponentJSON?) -> [String:ComponentJSON]? {
        guard let choice = choices.first, choices.count == 1, choice.fieldID == entry,
              !scopes.isEmpty, Set(scopes).count == scopes.count, missingServiceScopes(entry).isEmpty
        else { return nil }
        guard !GroupSourceConsent.isHealth(entry) || (healthDisplayConsent && method == "oauth") else { return nil }
        let source = ComponentServiceSource.source(entry)
        let address = endpoint.trimmed
        var payload: [String:ComponentJSON] = ["scopes":.array(scopes.map(ComponentJSON.string))]
        if let source {
            guard !source.requiresNextcloudLogin, method == source.method, choice.text("origin") == source.origin else { return nil }
        }
        if method == "oauth" {
            guard replacing == nil, subject.isEmpty, !limited, let profile,
                  profile.fieldID == entry, profile["origin"] == choice["origin"],
                  let consent = ReviewedAccountConsent(profile), Set(scopes).isSubset(of:consent.map.keys)
            else { return nil }
            if entry == "homeassistant" {
                guard profile.flag("mcp"), address == profile.text("issuer") else { return nil }
            }
        } else {
            guard let source, profile == nil, Set(scopes).isSubset(of:manualScopes),
                  !limited || expiry > .now else { return nil }
            if limited { payload["expiresAt"] = .number(expiry.timeIntervalSince1970.rounded(.up)) }
            if let replacing {
                guard replacing.text("installation") == installation, replacing.text("entry") == entry,
                      replacing.text("declaration") == entry, replacing["origin"] == choice["origin"],
                      replacing.text("method") == method, replacing.allowsCredentialReplacement,
                      UUID(uuidString:replacing.fieldID) != nil, Set(scopes).isSubset(of:replacing.strings("scopes")),
                      address.isEmpty, !privateNetwork else { return nil }
                payload["connection"] = .string(replacing.fieldID)
                return payload
            }
            guard source.validSubject(subject.trimmed) else { return nil }
        }
        guard declaration == entry, !name.trimmed.isEmpty, name.trimmed.utf8.count <= 160 else { return nil }
        if entry == "shopify" {
            guard method == "oauth", let shop = profile?["endpoint"]?.stringValue, address.isEmpty,
                  !privateNetwork else { return nil }
            payload["endpoint"] = .string(shop)
            payload["privateNetwork"] = .bool(false)
        } else if entry == "mastodon" {
            guard method == "oauth", endpoint == address, MastodonSignIn.accepts(address), !privateNetwork else { return nil }
            payload["endpoint"] = .string(address)
            payload["privateNetwork"] = .bool(false)
        } else if source?.bound == true {
            guard ComponentServiceSource.validInstance(address) else { return nil }
            payload["endpoint"] = .string(address)
            payload["privateNetwork"] = .bool(privateNetwork)
        } else if !address.isEmpty || privateNetwork { return nil }
        payload["installation"] = .string(installation)
        payload["entry"] = .string(entry)
        payload["declaration"] = .string(declaration)
        payload["origin"] = choice["origin"]
        payload["name"] = .string(name.trimmed)
        payload["method"] = .string(method)
        payload["subject"] = .string(method == "oauth" ? "oauth" : subject.trimmed)
        return payload
    }
}

struct ServiceAccountForm: View {
    let source: ComponentServiceSource?
    let profile: ComponentJSON?
    let replacing: ComponentJSON?
    let scopes: [String]
    @Binding var draft: ComponentAccountDraft
    @Binding var secret: String
    var replacementLabel: String? = nil

    private var consent: ReviewedAccountConsent? { profile.flatMap(ReviewedAccountConsent.init) }
    private var accountLabel: String {
        if source?.isBot == true { return ccText("Numeric bot user ID", "机器人的数字用户 ID") }
        return switch source?.id {
        case "wordpress": L10n.text("WordPress username")
        case "trello": ccText("Trello member ID", "Trello 成员 ID")
        case "sentry": ccText("Numeric Sentry organization ID", "Sentry 组织数字 ID")
        case "stripe": ccText("Stripe sandbox account ID", "Stripe 沙箱账户 ID")
        default: L10n.text("Numeric user ID")
        }
    }
    private var credentialLabel: String {
        if source?.isBot == true { return ccText("Bot token", "机器人令牌") }
        if source?.id == "trello" { return ccText("API key and token", "API 密钥和令牌") }
        if source?.id == "stripe" { return ccText("Restricted sandbox key", "沙箱受限密钥") }
        if source?.id == "sentry" { return ccText("Internal integration token", "内部集成令牌") }
        if source?.method == "appPassword" { return L10n.text("App-specific password") }
        if ["zotero","openalex","pubmed","usda","aeroapi","googlebooks","youtubepublic","immich"].contains(source?.id ?? "") {
            return L10n.text("Service API key")
        }
        return L10n.text("Access token")
    }

    static func serviceAction(_ scope: String, entry: String) -> String? {
        if let label = GroupSourceConsent.label(scope, entry:entry) { return label }
        return switch (entry, scope) {
        case ("wordpress", "posts.read"): ccText("Read posts, drafts, tags and categories", "读取文章、草稿、标签和分类")
        case ("wordpress", "posts.write"): ccText("Create, edit and submit drafts for review", "新建、编辑和提交草稿供审核")
        case ("wordpress", "posts.publish"): ccText("Publish or schedule posts", "发布文章或安排定时发布")
        case ("wordpress", "media.upload"): ccText("Upload images to this site", "上传图片到此站点")
        case ("airtable", "read"), ("airtableagent", "read"): ccText("Read table records", "读取表格记录")
        case ("airtable", "write"): ccText("Create and update table records", "新增和修改表格记录")
        case ("googlecalendar", "read"), ("outlookcalendar", "read"): ccText("Read calendar events", "读取日历事件")
        case ("googlecalendar", "write"), ("outlookcalendar", "write"): ccText("Change calendar events", "修改日历事件")
        case ("googletasks", "read"), ("mstodo", "read"), ("todoist", "read"): ccText("Read tasks and lists", "读取任务和清单")
        case ("googletasks", "write"), ("mstodo", "write"), ("todoist", "write"): ccText("Change tasks and lists", "修改任务和清单")
        case ("youtube", "read"): ccText("Read your YouTube account and playlists", "读取你的 YouTube 账户和播放列表")
        case ("youtube", "write"): ccText("Manage YouTube content, including deleting items", "管理 YouTube 内容，包括删除内容")
        case ("googlebookslibrary", "library"): ccText("Manage your Google Books library", "管理你的 Google 图书馆藏")
        case ("zoom", "list"): ccText("List meetings", "列出会议")
        case ("zoom", "read"): ccText("Read meeting details and join links", "读取会议详情和加入链接")
        case ("zoom", "summary"): ccText("Read meeting summaries", "读取会议摘要")
        case ("zoom", "recordings"): ccText("Read meeting recordings", "读取会议录制内容")
        case ("zoom", "transcript"): ccText("Read meeting transcripts", "读取会议转录")
        case ("zoom", "create"): ccText("Create meetings", "创建会议")
        case ("zoom", "update"), ("zoomagent", "update"): ccText("Reschedule meetings", "更改会议时间")
        case ("zoom", "cancel"): ccText("Cancel meetings", "取消会议")
        case ("zoomagent", "search"): ccText("Search meetings", "搜索会议")
        case ("zotero", "library.read"): ccText("Read library records", "读取文献库记录")
        case ("zotero", "library.write"): ccText("Edit library records", "编辑文献库记录")
        case ("raindrop", "bookmarks.read"): ccText("Read bookmarks and highlights", "读取书签和标注")
        case ("raindrop", "bookmarks.write"): ccText("Change bookmarks", "修改书签")
        case ("readwise", "highlights.read"): ccText("Read highlights", "读取标注")
        case ("readwise", "highlights.write"): ccText("Create highlights", "创建标注")
        case ("reader", "documents.read"): ccText("Read saved documents", "读取已保存的文档")
        default: nil
        }
    }

    private func label(_ scope: String) -> String? {
        if let label = Self.serviceAction(scope, entry: draft.declaration) { return label }
        if source?.id == "immich" { return ImmichSelection.label(scope) }
        if source?.id == "paperless" {
            switch scope {
            case "documents.read": return L10n.text("Find documents in the selected category and list versions")
            case "documents.preview": return L10n.text("Preview original and archived documents")
            case "documents.edit": return L10n.text("Change document titles and tags")
            case "documents.upload": return L10n.text("Upload reviewed files and check processing status")
            default: return nil
            }
        }
        return switch scope {
        case "schema" where draft.declaration.hasPrefix("airtable"): L10n.text("Read Airtable base structure")
        case "identity" where draft.declaration == "zoom": L10n.text("Verify your Zoom account")
        case "public" where profile?.fieldID == "trakt":
            L10n.text("View and manage your Trakt watchlist, ratings and viewing history")
        case "read": L10n.text("Read service data")
        case "write": L10n.text("Make changes in this service")
        case "add": L10n.text("Add new items")
        case "calendars": L10n.text("List calendars")
        case "busy": L10n.text("Check availability")
        case "file": L10n.text("Access files chosen with this service’s picker")
        case "account_info.read": L10n.text("Read account information")
        case "files.metadata.read": L10n.text("Browse file information")
        case "files.content.read": L10n.text("Read file contents")
        case "files.content.write": L10n.text("Change files and folders")
        case "assist.read": L10n.text("Check selected devices")
        case "assist.light": L10n.text("Control selected lights")
        case "assist.scene": L10n.text("Apply reviewed lighting presets")
        case "history.read": L10n.text("Read selected sensor history")
        default: nil
        }
    }

    var body: some View {
        if let replacing {
            VStack(alignment: .leading, spacing: 6) {
                Text(verbatim:replacementLabel ?? replacing.fieldName)
                Text(L10n.text("Use the same account and keep or reduce its scopes. Review bindings in every Area before using them again."))
                    .desktopUIFont(.callout)
            }
        } else {
            DesktopEditableField(L10n.text("Account name"), text: $draft.name, kind: .name)
            if let source, source.needsLogin {
                VStack(alignment: .leading, spacing: 6) {
                    DesktopEditableField(accountLabel, text: $draft.subject)
                    if !draft.subject.isEmpty && !source.validSubject(draft.subject.trimmed) {
                        Text(L10n.text("Check the user ID or username in this service’s account settings."))
                            .desktopUIFont(.caption).foregroundStyle(DesktopWarning())
                    }
                }
            }
            if profile?.fieldID == "shopify", let endpoint = profile?["endpoint"]?.stringValue {
                LabeledContent(ccText("Approved store", "获准店铺")) { Text(verbatim:endpoint) }
                    .desktopUIFont(.callout).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            } else if source?.id == "mastodon" {
                VStack(alignment: .leading, spacing: 6) {
                    DesktopEditableField(ccText("Mastodon instance", "Mastodon 实例地址"), text: $draft.endpoint,
                                         placeholder: "https://social.example.org")
                        .onChange(of:draft.endpoint) { _,_ in draft.privateNetwork = false }
                    Text(ccText("Enter the public HTTPS address of your instance in lowercase, without a port, path or trailing slash. Aides registers a new client there for each sign-in.",
                                "输入实例的公共 HTTPS 地址，使用小写，不含端口、路径和末尾斜线。每次登录时，Aides 都会在该实例注册新的客户端。"))
                        .desktopUIFont(.caption).fixedSize(horizontal:false,vertical:true)
                    if !draft.endpoint.isEmpty && !MastodonSignIn.accepts(draft.endpoint) {
                        Text(MastodonSignIn.Failure.instance.message).desktopUIFont(.callout).foregroundStyle(DesktopWarning())
                    }
                }
            } else if source?.bound == true { instance }
            if let profile {
                if profile.fieldID != "mastodon" {
                    let issuer = profile["issuer"]?.stringValue ?? URL(string:profile.text("authorizationURL"))?.host ?? ""
                    Text(L10n.text("Sign in at \(issuer). Aides uses the account name only as a label."))
                        .desktopUIFont(.callout)
                }
                if profile.fieldID == "xero" {
                    Text(XeroConsent.purpose).desktopUIFont(.callout).fixedSize(horizontal:false,vertical:true)
                    Text(XeroConsent.revocation).desktopUIFont(.callout).foregroundStyle(DesktopWarning())
                        .fixedSize(horizontal:false,vertical:true)
                }
                if profile.fieldID == "airtable" {
                    Text(L10n.text("To revoke access later, open your Airtable profile menu, choose Integrations → Third-party integrations, select this integration and choose Revoke access."))
                        .desktopUIFont(.callout).fixedSize(horizontal:false,vertical:true)
                }
                if let resource = consent?.resource {
                    LabeledContent(ccText("MCP resource", "MCP 资源")) { Text(verbatim:resource) }
                        .textSelection(.enabled).desktopUIFont(.callout)
                }
                if let required = consent?.required, !required.isEmpty {
                    LabeledContent(L10n.text("Required for sign-in")) {
                        VStack(alignment:.leading) {
                            ForEach(required.sorted(),id:\.self) { permission in
                                Text(verbatim:Self.signInPurpose(permission)).textSelection(.enabled)
                            }
                        }
                    }.desktopUIFont(.callout)
                }
                Text(L10n.text("Choose permissions, then sign in using the browser on this Mac."))
                    .desktopUIFont(.callout)
            } else if let source, !source.bound {
                Text(verbatim:source.origin).desktopUIFont(.callout).textSelection(.enabled)
            }
        }
        if profile == nil {
            VStack(alignment: .leading, spacing: 6) {
                if source?.id == "youtubepublic" {
                    Text(L10n.text("Only the authorized YouTube project operator may provide the approved search key. Do not use a personal API key."))
                        .desktopUIFont(.callout).foregroundStyle(DesktopWarning())
                }
                if source?.id == "raindrop" {
                    Text(L10n.text("A personal Raindrop token can access your entire account. Use your own token only in a trusted personal workspace."))
                        .desktopUIFont(.callout).foregroundStyle(DesktopWarning())
                }
                if source?.isBot == true {
                    Text(ccText("Use a dedicated bot. Enter its user ID and bot token, never a personal account token. Each chat must be linked and confirmed separately before messages can be exchanged.",
                                "请使用专用机器人，填写机器人的用户 ID 和令牌，切勿输入个人账户令牌。每个会话均需单独绑定并确认后方可收发消息。"))
                        .desktopUIFont(.callout).fixedSize(horizontal: false, vertical: true)
                }
                if source?.id == "trello" {
                    Text(ccText("Use the 24-character lowercase member ID. Enter the API key and token together as APIKEY:TOKEN.",
                                "使用 24 位小写成员 ID。将 API 密钥与令牌按 APIKEY:TOKEN 格式一并输入。"))
                        .desktopUIFont(.callout).fixedSize(horizontal: false, vertical: true)
                }
                if source?.id == "stripe" {
                    Text(ccText("Use an acct_ ID and a read-only rk_test_ key from the same sandbox. Never enter a live or unrestricted key.",
                                "请使用同一沙箱中的 acct_ 账户 ID 和只读的 rk_test_ 密钥。切勿输入生产密钥或全权限密钥。"))
                        .desktopUIFont(.callout).fixedSize(horizontal: false, vertical: true)
                }
                if source?.id == "sentry" {
                    Text(ccText("Use the organization’s numeric ID and its read-only internal integration token.",
                                "请使用组织的数字 ID 和该组织内部集成的只读令牌。"))
                        .desktopUIFont(.callout).fixedSize(horizontal: false, vertical: true)
                }
                if source?.id == "wordpress" {
                    Text(L10n.text("Self-hosted WordPress only. WordPress.com needs a separate sign-in service that is unavailable. Create a 24-character application password in your site profile. Never enter your login password."))
                        .desktopUIFont(.callout)
                }
                DesktopEditableField(credentialLabel, text: $secret, secure: true)
            }
        }
        Section {
            ForEach(scopes,id:\.self) { scope in
                Toggle(isOn:binding(scope)) {
                    Text(verbatim:label(scope) ?? scope).fixedSize(horizontal:false,vertical:true)
                }.toggleStyle(.switch)
                    .accessibilityIdentifier("service-permission-" + draft.declaration + "-" + scope)
            }
            DisclosureGroup(ccText("Permission codes", "权限代码")) {
                VStack(alignment:.leading,spacing:8) {
                    ForEach(scopes,id:\.self) { scope in
                        VStack(alignment:.leading,spacing:2) {
                            if let title = label(scope) { Text(verbatim:title) }
                            Text(verbatim:scope).foregroundStyle(DesktopSecondary())
                            if let remote = consent?.map[scope], remote != scope {
                                Text(verbatim:remote).foregroundStyle(DesktopSecondary())
                            }
                        }
                    }
                    if let required = consent?.required, !required.isEmpty {
                        Text(L10n.text("Required for sign-in"))
                        Text(verbatim:required.sorted().joined(separator:"\n")).foregroundStyle(DesktopSecondary())
                    }
                }.desktopUIFont(.callout).fixedSize(horizontal:false,vertical:true).textSelection(.enabled)
            }
            if let replacing {
                let removed = replacing.strings("scopes").filter { !draft.scopes.contains($0) }
                if !removed.isEmpty {
                    VStack(alignment:.leading, spacing:4) {
                        Text(ccText("Replacing the credential removes these permissions from this connection in every Area.",
                                    "替换凭据后，此连接在所有领域都将失去以下权限。"))
                        ForEach(removed,id:\.self) { scope in Text(verbatim:label(scope) ?? scope) }
                    }.desktopUIFont(.callout).foregroundStyle(DesktopWarning())
                }
            }
            if draft.declaration == "shopify" {
                Text(ccText("For the low-stock report, select both products and inventory. Inventory includes location names. Orders require separate permission.",
                            "低库存报表需要同时勾选商品和库存。库存权限已包含库位名称，订单需要单独授权。"))
                    .desktopUIFont(.caption).foregroundStyle(DesktopSecondary()).fixedSize(horizontal:false,vertical:true)
            }
            let missing = draft.missingServiceScopes(draft.declaration)
            if !missing.isEmpty {
                VStack(alignment:.leading,spacing:4) {
                    Text(L10n.text("Also select these permissions to continue"))
                    ForEach(missing,id:\.self) { scope in Text(verbatim:label(scope) ?? scope) }
                }
                    .desktopUIFont(.callout).foregroundStyle(DesktopWarning())
                    .fixedSize(horizontal:false,vertical:true)
                    .accessibilityIdentifier("service-missing-permissions-" + draft.declaration)
            }
        } header: {
            DesktopSectionHeader(L10n.text("Service permissions"))
        } footer: {
            Text(L10n.text("Select the permissions needed for your actions. You’ll choose resources separately for each Area."))
        }
    }

    @ViewBuilder private var instance: some View {
        VStack(alignment: .leading, spacing: 6) {
            DesktopEditableField(L10n.text("Instance URL"), text: $draft.endpoint, placeholder: "https://example.org/team")
                .onChange(of:draft.endpoint) { _,_ in draft.privateNetwork = false; secret = "" }
            Text(L10n.text("Enter the HTTPS address of your instance, including any tenant path. Omit API paths and credentials."))
                .desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
            if !draft.endpoint.trimmed.isEmpty {
                if !ComponentServiceSource.validInstance(draft.endpoint.trimmed) ||
                    (profile != nil && draft.endpoint.trimmed != profile?.text("issuer")) {
                    Text(L10n.text("Check the instance address. Browser sign-in requires the exact address approved by the host."))
                        .desktopUIFont(.callout).foregroundStyle(DesktopWarning())
                } else {
                    Toggle(L10n.text("Allow this private network endpoint"),isOn:$draft.privateNetwork)
                        .toggleStyle(.switch).onChange(of:draft.privateNetwork) { _,_ in secret = "" }
                }
            }
        }
    }

    static func signInPurpose(_ permission: String) -> String {
        switch permission {
        case "openid": ccText("Verify account identity", "验证账户身份")
        case "User.Read": ccText("Read your Microsoft profile", "读取你的 Microsoft 个人资料")
        case "offline_access": ccText("Keep access when you are away", "离开后仍可保持访问")
        default: permission
        }
    }

    private func binding(_ scope: String) -> Binding<Bool> {
        Binding(get:{ draft.scopes.contains(scope) },set:{ enabled in
            var selection = Set(draft.scopes)
            if enabled { selection.insert(scope) } else { selection.remove(scope) }
            draft.scopeText = selection.sorted().joined(separator:", ")
        })
    }
}
