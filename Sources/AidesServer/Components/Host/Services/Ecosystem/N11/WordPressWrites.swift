import AidesCore
import Foundation

struct WordPressDraft: Sendable {
    let title, body: String
    let categories, tags: [Int]
    let image: Int

    init(_ input: CJ) throws {
        title = try input.field("title")
        body = try input.field("body")
        guard WordPressPost.plain(title,limit:512), !title.contains(where: \.isNewline),
              WordPressPost.plain(body,limit:4096) else { throw ComponentAdapterError.invalid }
        func terms(_ key: String) throws -> [Int] {
            guard let text = input[key]?.stringValue, !text.isEmpty else { return [] }
            let ids = try text.components(separatedBy:",").map {
                try WordPressClient.id($0.trimmingCharacters(in:.whitespaces))
            }
            guard ids.count <= 20, Set(ids).count == ids.count else { throw ComponentAdapterError.invalid }
            return ids.sorted()
        }
        categories = try terms("categories")
        tags = try terms("tags")
        let feature = input["image"]?.text ?? ""
        image = ["0",""].contains(feature) ? 0 : try WordPressClient.id(feature)
    }

    var description: String {
        "\(title.debugDescription)\n\(body.debugDescription)\nCategories / 分类 \(categories) · Tags / 标签 \(tags) · Image / 特色图 #\(image)"
    }

    func equals(_ post: WordPressPost, creating: Bool = false) -> Bool {
        title.utf8.elementsEqual(post.title.utf8) && body.utf8.elementsEqual(post.body.utf8) &&
        ((creating && categories.isEmpty) || post.categories == categories) && tags == post.tags && image == post.image
    }

    func payload(author: Int, creating: Bool) throws -> CJ {
        guard creating || !categories.isEmpty else { throw ComponentAdapterError.invalid }
        var fields: [String:CJ] = ["status":.string("draft"),"title":.string(title),"content":.string(body),
                                   "tags":.array(tags.map(CJ.int)),"featured_media":.int(image)]
        if !categories.isEmpty { fields["categories"] = .array(categories.map(CJ.int)) }
        if creating { fields["author"] = .int(author) }
        return .object(fields)
    }

    /// Accept a site-local RFC 3339 time with its actual UTC offset. The
    /// spring gap fails the round trip. The offset disambiguates the fall fold.
    static func schedule(_ stamp: String, zone: String, now: Date) throws -> String {
        let location = try WordPressClient.Identity.timeZone(zone)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier:"en_US_POSIX")
        formatter.calendar = Calendar(identifier:.gregorian)
        formatter.timeZone = location
        formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ssxxx"
        formatter.isLenient = false
        guard let date = formatter.date(from:stamp), formatter.string(from:date) == stamp,
              date.timeIntervalSince(now) >= 120 else { throw ComponentAdapterError.invalid }
        return utc(date)
    }

    static func utc(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        return String(formatter.string(from:date).dropLast())
    }
}

extension WordPressClient {
    func post(_ id: String) async throws -> WordPressPost {
        _ = try Self.id(id)
        let response = try await get(["posts",id], ["context":"edit","_fields":WordPressPost.fields])
        let result = try WordPressPost(Self.decode(response),client:self)
        guard result.id == id, result.author == user else { throw ComponentAdapterError.denied }
        return result
    }

    func verifyMedia(_ id: String) async throws -> CJ {
        _ = try Self.id(id)
        let response = try await get(["media",id], ["context":"edit","_fields":"id,media_type,mime_type,alt_text,author"])
        let media = try Self.decode(response)
        guard try Self.id(media["id"]) == id, try Self.id(media["author"]) == user,
              media["media_type"] == .string("image"),
              ["image/png","image/jpeg"].contains(media["mime_type"]?.text ?? "") else { throw ComponentAdapterError.denied }
        return media
    }

    func write(_ operation: String, input: CJ, site: Identity, now: Date = .now) async throws -> CJ {
        let creating = operation == "create"
        let draft = try WordPressDraft(input)
        var path = Self.root + ["posts"]
        let desired: String
        let payload: CJ
        if ["publish","schedule"].contains(operation) && !site.publish { throw ComponentAdapterError.denied }
        if operation == "compare" {
            let latest = try await post(input.field("id"))
            let conflict = latest.version != input["version"]?.text || !latest.editable
            return .object(["conflict":.bool(conflict), "saved":.bool(draft.equals(latest)),
                            "remote":.string(try WordPressDraft.describe(latest)),
                            "local":.string(draft.description), "modified":.string(latest.modified),
                            "checked":.string(conflict ? "" : latest.version)])
        }
        if draft.image != 0 { _ = try await verifyMedia(String(draft.image)) }
        if !creating {
            let current = try await post(input.field("id"))
            guard current.editable, current.version == input["version"]?.text, current.version == input["checked"]?.text,
                  input["zone"] == .string(site.zone) else { throw ComponentAdapterError.conflict }
            path.append(current.id)
            if operation != "edit" {
                guard draft.equals(current) else { throw ComponentAdapterError.conflict }
            } else {
                guard current.status == "draft", !draft.equals(current) else { throw ComponentAdapterError.conflict }
            }
            if operation == "submit" && current.status != "draft" { throw ComponentAdapterError.conflict }
        }
        switch operation {
        case "edit","create":
            desired = "draft"
            payload = try draft.payload(author:Self.id(user),creating:creating)
        case "submit":
            desired = "pending"
            payload = .object(["status":.string(desired)])
        case "publish","schedule":
            desired = operation == "publish" ? "publish" : "future"
            let utc = operation == "schedule" ? try WordPressDraft.schedule(input.field("when"),zone:site.zone,now:now)
                                              : WordPressDraft.utc(now)
            payload = .object(["status":.string(desired), "date_gmt":.string(utc)])
        default: throw ComponentAdapterError.denied
        }
        // WordPress core lacks atomic compare-and-set. Never replay a POST
        // or treat an acknowledgement alone as a verified write.
        let reply = try await send(.post(payload),path,[.init(name:"_fields",value:"id,status")])
        let ack = try Self.decode(reply,status:creating ? 201 : 200)
        let id = try Self.id(ack["id"])
        guard (creating || id == input["id"]?.text), ack["status"] == .string(desired)
        else { throw ComponentAdapterError.unknown }
        let updated = try await post(id)
        guard updated.status == desired, draft.equals(updated,creating:creating),
              operation != "schedule" || payload["date_gmt"]?.text == updated.utc
        else { throw ComponentAdapterError.unknown }
        return .object(["id":.string(id),"status":.string(desired),"link":.string(updated.link),
                        "date":.string(updated.date),"zone":.string(site.zone),"version":.string(updated.version)])
    }
}

extension WordPressDraft {
    static func describe(_ post: WordPressPost) throws -> String {
        if post.editable { return try WordPressDraft(.object(post.values)).description }
        return "\(post.title.prefix(200))\n\(post.body.prefix(1000))"
    }
}
