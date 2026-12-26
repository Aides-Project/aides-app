import AidesCore
import Foundation

/// Each operation is pinned to the user's Blogger connection. Discovery can
/// list names, IDs and domains before the first blog resource is selected.
struct BloggerIntent: Sendable {
    static let origin = "https://www.googleapis.com"
    static let routes: [ServiceRoute] = {
        func route(_ op: String, _ fields: Set<String>, action: String = "read") -> ServiceRoute {
            ServiceRoute(profile: "blogger", operation: op, action: action, origin: origin,
                         endpoint: .official(origin), methods: ["oauth"],
                         scopes: action == "read" ? ["read"] : ["read","write"],
                         callers: op == "queue" ? ["view","widget"] : ["view"],
                         inputs: op == "blogs" ? [] : fields.union(["resource"]),
                         requiresResource: op != "blogs", uses: [.display])
        }
        let draft: Set<String> = ["title","body","labels"]
        let create = draft.union(["domain","author","version"])
        let edit = create.union(["id"])
        let publish = edit.union(["zone","audience"])
        return [route("blogs", []), route("posts", ["state","page","label"]), route("queue", []),
                route("detail", ["id"]), route("compare", draft.union(["id"])),
                route("create", create, action: "create"), route("edit", edit, action: "update"),
                route("publish", publish, action: "update"),
                route("schedule", publish.union(["when"]), action: "update")]
    }()

    let operation, blog, binding: String
    let input: CJ
    var post: String { input["id"]?.text ?? "" }
    var version: String { input["version"]?.text ?? "" }
    var author: String { input["author"]?.text ?? "" }
    var domain: String { input["domain"]?.text ?? "" }
    var zone: String { input["zone"]?.text ?? "" }
    var publishing: Bool { operation == "publish" || operation == "schedule" }

    static func validID(_ value: String) -> Bool {
        value.wholeMatch(of: /[1-9][0-9]{0,19}/) != nil
    }

    static func validAuthor(_ value: String) -> Bool {
        value.wholeMatch(of: /[0-9]{1,32}/) != nil && value.contains(where: { $0 != "0" })
    }

    static func validDomain(_ value: String) -> Bool {
        let parts = value.components(separatedBy: ".")
        return value.utf8.count <= 253 && parts.count > 1 &&
            parts.last?.wholeMatch(of: /[a-z]{2,63}/) != nil &&
            parts.allSatisfy { $0.wholeMatch(of: /[a-z0-9][a-z0-9-]{0,62}/) != nil && !$0.hasSuffix("-") }
    }

    init(_ operation: String, input: CJ, selector: String?, settings: CJ, caller: String,
         scopes: Set<String>, subject: String, binding: String) throws {
        guard let route = Self.routes.first(where: { $0.operation == operation }),
              route.callers.contains(caller), route.scopes.isSubset(of: scopes), scopes.isSubset(of: ["read","write"]),
              subject != "oauth", subject.wholeMatch(of: /[A-Za-z0-9_-]{1,255}/) != nil, !binding.isEmpty,
              let fields = input.objectValue, route.inputs.isSuperset(of: fields.keys),
              fields.values.allSatisfy({ $0.stringValue != nil })
        else { throw ComponentAdapterError.denied }
        if route.requiresResource {
            guard let selector, Self.validID(selector), input["resource"] == .string(selector),
                  settings["resources"]?.strings.contains(selector) == true else { throw ComponentAdapterError.denied }
        } else if selector != nil { throw ComponentAdapterError.denied }
        self.operation = operation
        self.input = input
        self.blog = selector ?? ""
        self.binding = binding
        if !post.isEmpty || ["detail","edit","publish","schedule"].contains(operation) {
            guard Self.validID(post) else { throw ComponentAdapterError.invalid }
        }
        if route.action != "read" {
            guard Self.validAuthor(author), Self.validDomain(domain), version.wholeMatch(of: /[0-9a-f]{64}/) != nil
            else { throw ComponentAdapterError.invalid }
            if publishing {
                guard input["audience"] == .string("public"),
                      zone == "UTC" || TimeZone.knownTimeZoneIdentifiers.contains(zone)
                else { throw ComponentAdapterError.denied }
            }
        }
    }

    /// Recompute before dispatch. The exact numeric offset disambiguates fall
    /// transitions, and round-tripping through the named zone rejects gaps.
    func schedule(now: Date) throws -> String? {
        guard operation == "schedule" else { return nil }
        let stamp = input["when"]?.text ?? ""
        let format = DateFormatter()
        format.locale = Locale(identifier:"en_US_POSIX")
        format.calendar = Calendar(identifier:.gregorian)
        format.timeZone = TimeZone(identifier:zone)
        format.dateFormat = "yyyy-MM-dd'T'HH:mm:ssxxx"
        format.isLenient = false
        guard let date = format.date(from:stamp), format.string(from:date) == stamp,
              date.timeIntervalSince(now) >= 120 else { throw ComponentAdapterError.invalid }
        return date.ISO8601Format()
    }
}

/// Only a reversible text subset can be edited. Display strings go to native
/// text views. No HTML parser, script, image loader or browser runs on input.
struct BloggerDraft: Sendable {
    let title, body: String
    let labels: [String]

    static func safe(_ value: String, multiline: Bool = false) -> Bool {
        !value.unicodeScalars.contains {
            !(multiline && $0.value == 10) && (CharacterSet.controlCharacters.contains($0) ||
                CharacterSet.newlines.contains($0) || $0.properties.isBidiControl)
        }
    }

    static func validLabel(_ value: String) -> Bool {
        (1...100).contains(value.utf8.count) && safe(value) &&
            value.trimmingCharacters(in:.whitespaces) == value && !value.contains(where: { ",<>".contains($0) })
    }

    init(_ input: CJ) throws {
        title = input["title"]?.text ?? ""
        body = input["body"]?.text ?? ""
        let raw = input["labels"]?.text ?? ""
        labels = raw.isEmpty ? [] : raw.components(separatedBy:",").map { $0.trimmingCharacters(in:.whitespaces) }
        guard (1...150).contains(title.utf8.count), Self.safe(title),
              title.trimmingCharacters(in:.whitespaces) == title, !title.contains("<"), !title.contains(">"),
              body.utf8.count <= 8192, !body.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty,
              Self.safe(body,multiline:true), raw.utf8.count <= 200, labels.count <= 20,
              Set(labels).count == labels.count, labels.allSatisfy(Self.validLabel)
        else { throw ComponentAdapterError.invalid }
    }

    var html: String {
        let text = body.replacingOccurrences(of:"&",with:"&amp;")
            .replacingOccurrences(of:"<",with:"&lt;").replacingOccurrences(of:">",with:"&gt;")
            .replacingOccurrences(of:"\n",with:"<br />")
        return "<p>" + text + "</p>"
    }

    var payload: CJ {
        .object(["title":.string(title),"content":.string(html),"labels":.array(labels.map(CJ.string))])
    }

    var preview: String { [title,body,labels.joined(separator:", ")].joined(separator:"\n\n") }

    func review(_ intent: BloggerIntent, account: String, now: Date) throws -> String {
        let effect: String
        switch intent.operation {
        case "create": effect = "Create remote draft / 保存站内草稿"
        case "edit": effect = "Replace draft / 替换草稿"
        case "publish": effect = "Publish now / 立即发布"
        case "schedule":
            guard let utc = try intent.schedule(now:now) else { throw ComponentAdapterError.invalid }
            effect = "Schedule / 定时发布 " + (intent.input["when"]?.text ?? "") + " · " + utc
        default: throw ComponentAdapterError.denied
        }
        var lines = ["Blogger · \(account.debugDescription) · \(intent.domain) #\(intent.blog)",
                     "Author / 作者 #\(intent.author) · \(effect) \(intent.post)"]
        if intent.publishing {
            lines.append("\(intent.zone) · Anyone may read. Verify Blogger reader settings. / 可能公开，请核对博客读者设置。")
        } else {
            lines.append("Blog editors may read. / 博客编辑者可能可见。")
        }
        lines += ["Title / 标题 " + title.debugDescription, "Labels / 标签 " + labels.description,
                  "Text / 正文 " + body.debugDescription, "Review / 预览 " + intent.version]
        return lines.joined(separator:"\n")
    }
}
