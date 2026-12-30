import AidesCore
import Foundation

/// Mail is not a generic record source. Human views and model queries have
/// separate destinations, references and lifetimes, including for local models.
enum ContentUse {
    private static let services = ["fastmail", "outlook", "gmail", "gmailagent", "icloud", "imap", "smtp", "icloudsmtp"]
    private static let rights = ["find":"mail.list", "extract":"mail.body", "change":"mail.organize", "trash":"mail.trash"]

    static func mail(_ execution: CJ, account: CJ? = nil) -> Bool {
        if let profile = execution["profile"]?["id"]?.stringValue, services.contains(profile) { return true }
        if account?["permissions"]?.strings.contains(where: { $0.hasPrefix("mail.") }) == true { return true }
        if let id = account?["declaration"]?.stringValue, services.contains(id) { return true }
        return googleMail(account?["origin"]?.stringValue) || googleMail(account?["endpoint"]?.stringValue)
            || googleMail(execution["url"]?.stringValue)
    }

    static func isolated(_ execution: CJ, account: CJ? = nil) -> Bool {
        DriveUse.matches(execution,account:account) || mail(execution,account:account)
    }

    /// These adapters expose a one-turn, non-persistent result only after
    /// human review. Their source-specific authorization stays separate.
    static func privateTurn(_ execution: CJ) -> Bool {
        isolated(execution) || LogHost.extract(execution) || DataPurposePolicy.managed(execution)
    }

    private static func googleMail(_ value: String?) -> Bool {
        guard let value, let host = URLComponents(string: value)?.host?.lowercased()
            .trimmingCharacters(in: CharacterSet(charactersIn: ".")) else { return false }
        return ["gmail.com","googlemail.com","gmail.googleapis.com","gmailmcp.googleapis.com"].contains {
            host == $0 || host.hasSuffix("." + $0)
        } || (host == "www.googleapis.com" && value.lowercased().contains("/gmail/"))
    }

    /// Only the host's installed MLX runtime or the in-process test model.
    /// An approval for cloud use elsewhere is not a deletion guarantee.
    static func localGoogleModel(_ basis: TaskBasis) -> Bool {
        guard basis.agentVersion == 1, basis.target.endpoint.isEmpty, basis.target.connection == nil,
              basis.method == nil, basis.reviewer == nil else { return false }
        #if DEBUG
        if basis.target.provider == .mock { return true }
        #endif
        return basis.target.provider == .mlx
    }

    static func permits(_ op: CJ, account row: CJ?, basis: TaskBasis?, explicit: Bool,
                        binding: UUID? = nil) -> Bool {
        let allowed = explicit || binding.map { basis?.permitsAreaTool($0) == true } == true
        guard let execution = op["execution"] else { return false }
        if DataPurposePolicy.managed(execution) {
            guard allowed, !isolated(execution, account: row), HostContract.permits(op, "agent") else { return false }
            // The chooser also checks the installed operation's live grant.
            // A nil basis is for discovery only, never permission to dispatch.
            guard let basis else { return true }
            return (try? DataPurposePolicy.modelPurposes(basis)) != nil
        }
        if DriveUse.matches(execution,account:row) {
            return DriveUse.permits(op,account:row,basis:basis,explicit:explicit,binding:binding)
        }
        if LogHost.handles(execution) {
            guard allowed, row == nil, LogHost.extract(execution), op["id"] == .string("extract"),
                  op["effects"] == .array([.string("read")]) else { return false }
            guard let basis else { return true }
            return basis.agentVersion == 1 && basis.target.provider.isLocal
        }
        guard mail(execution, account: row) else { return true }
        guard allowed, execution["adapter"] == .string("host"), execution["capability"] == .string("service"),
              let profile = execution["profile"]?["id"]?.stringValue, profile != "gmail",
              ["fastmail","outlook","gmailagent","icloud","imap"].contains(profile),
              let row, let account = try? HostAccount.decode(row), !account.expired,
              account.declaration == profile, op["connection"] == .string(profile),
              let name = op["id"]?.stringValue, account.scopes.contains("mail.agent"),
              op["effects"]?.strings.contains("outbound") == true else { return false }
        if let permission = rights[name] {
            guard account.scopes.contains(permission) else { return false }
        } else {
            guard profile == "gmailagent", account.entry == profile,
                  let route = GmailAgentService.writing.first(where:{ $0.operation == name }),
                  execution["action"] == .string(route.action), route.scopes.isSubset(of:account.scopes),
                  op["availability"] == .array([.string("agent")]), HostContract.permits(op,"agent")
            else { return false }
        }
        if profile == "gmailagent" {
            guard account.entry == profile, account.origin == "https://gmailmcp.googleapis.com",
                  account.method == "oauth", account.endpoint == nil, !account.privateNetwork,
                  account.scopes.contains("mail.local"), !account.scopes.contains("mail.cloud")
            else { return false }
            return basis.map(localGoogleModel) ?? true
        } else if googleMail(account.origin) || googleMail(account.endpoint) { return false }
        // Discovery for the human chooser. Dispatch always supplies a frozen basis.
        guard let basis else { return !account.scopes.isDisjoint(with: ["mail.local","mail.cloud"]) }
        guard basis.agentVersion == 1 else { return false }
        if basis.target.provider.isLocal { return account.scopes.contains("mail.local") }
        return basis.approvedCloud && basis.method != nil && basis.target.connection != nil &&
            account.scopes.contains("mail.cloud") && (basis.reviewer == nil || account.scopes.contains("mail.local"))
    }

    static func authorize(_ request: HostRequest, account: HostAccount) throws {
        let row = try CJ.encoding(account)
        if DataPurposePolicy.managed(request.execution) {
            guard !isolated(request.execution, account: row),
                  let authority = request.purposeGrant, authority.expiresAt > .now,
                  let use = DataPurpose.destination(caller: request.caller, local: request.localModel),
                  authority.allowed.contains(use), request.execution == request.operation["execution"],
                  request.settings["connection"]?.uuid == account.id else { throw ComponentAdapterError.denied }
            return
        }
        if DriveUse.matches(request.execution,account:row) {
            return try DriveUse.authorize(request,account:account,row:row)
        }
        guard mail(request.execution, account: row) else { return }
        if request.caller != "agent" {
            guard account.declaration != "gmailagent",
                  account.declaration != "gmail" || request.caller == "view" else { throw ComponentAdapterError.denied }
            return
        }
        guard let basis = request.mailBasis, request.localModel == basis.target.provider.isLocal,
              request.profile == account.declaration,
              permits(request.operation, account: row, basis: basis,
                      explicit: basis.selectedConnectors?.contains(request.binding.id) == true, binding:request.binding.id) else {
            throw ComponentAdapterError.denied
        }
        if request.operation["id"] == .string("find") {
            for value in request.input.objectValue?.values ?? [:].values {
                if let text = value.stringValue { _ = try screen(text) }
            }
            let terms = ["keyword","sender","after","before","folder"]
            guard request.input["unread"] == .bool(true) || terms.contains(where: {
                request.input[$0]?.stringValue?.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty == false
            }) else { throw ComponentAdapterError.denied }
        }
    }

    static func screen(_ text: String, local: Bool = false) throws -> String {
        guard text.utf8.count <= 512 << 10 else { throw ComponentAdapterError.limit }
        let normalized = text.precomposedStringWithCompatibilityMapping
        let secret = #"(?i)(?:(?:password|passwd|passcode|authorization|cookie|token|api[_ -]?key|secret|signature|sig|验证码|密码)\s*["']?\s*[:=：]|\b(?:otp|verification code|验证码)\s+(?:is\s+)?\d|(?:https?|imaps?)://[^\s/]+@|/Users/|/private/)"#
        guard normalized.range(of: secret, options: .regularExpression) == nil,
              (try? CloudBoundary.validate(normalized, local: local)) != nil else { throw ComponentAdapterError.denied }
        return text
    }

    /// Only approved business fields are passed on, never account labels,
    /// mailbox names, cursor URLs, HTML, attachments or service error text.
    static func projection(_ result: CJ, operation: String) throws -> CJ {
        let denied = ComponentAdapterError.denied
        guard let status = result["status"]?.stringValue,
              ["ok","verified","partial","empty","unavailable","rateLimited","restricted","unsupported"].contains(status) ||
              (["send","reply","forward"].contains(operation) && status == "accepted")
        else { throw denied }
        var data = ["status":CJ.string(status)]
        func field(_ row: CJ, _ name: String, limit: Int) throws -> CJ {
            guard let string = row[name]?.stringValue, string.utf8.count <= limit else { throw denied }
            return .string(try screen(string))
        }
        switch operation {
        case "find":
            let rows = result["items"]?.list ?? []
            if rows.count > 5 { data["status"] = .string("partial") }
            data["items"] = .array(try rows.prefix(5).map { item -> CJ in
                .object(["id":try field(item,"id",limit:1024), "version":try field(item,"version",limit:512),
                         "date":try field(item,"date",limit:64), "sender":try field(item,"sender",limit:512),
                         "subject":try field(item,"subject",limit:1024)])
            })
        case "extract":
            if ["ok","partial"].contains(status) { data["text"] = try field(result,"text",limit:8192) }
        case "draft":
            if status == "verified" {
                data["id"] = try field(result,"id",limit:1024)
                data["version"] = try field(result,"version",limit:1024)
            } else if status != "rateLimited" { throw denied }
        case "send","reply","forward":
            guard ["accepted","rateLimited"].contains(status) else { throw denied }
        case "change","trash": break
        default: throw denied
        }
        let value = CJ.object(data)
        guard try JSONEncoder.sortedComponent(value).count <= 8192 else { throw ComponentAdapterError.limit }
        return value
    }
}
