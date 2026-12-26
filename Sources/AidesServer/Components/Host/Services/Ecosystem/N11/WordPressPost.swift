import AidesCore
import Foundation

/// Render source as inert text only, never parse remote markup as a web view.
/// Only short, unprotected, classic plain-text drafts can be modified.
struct WordPressPost: Sendable {
    static let fields = "id,author,status,title.raw,content.raw,modified_gmt,date,date_gmt,categories,tags,featured_media,link,password,excerpt.raw,slug,format,template"
    let id, author, title, body, status, modified, date, link, version: String
    let utc: String?
    let categories, tags: [Int]
    let image: Int
    let editable: Bool

    static func plain(_ text: String, limit: Int) -> Bool {
        !text.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty && text.utf8.count <= limit &&
        !text.contains("<") && !text.contains("[") && !text.unicodeScalars.contains {
            ($0.properties.generalCategory == .control && $0 != "\n" && $0 != "\t") || $0.properties.isBidiControl
        }
    }

    static func terms(_ value: CJ?) throws -> [Int] {
        guard let items = value?.arrayValue else { throw ComponentAdapterError.invalid }
        let result = try items.map { try WordPressClient.id(WordPressClient.id($0)) }
        guard Set(result).count == result.count else { throw ComponentAdapterError.invalid }
        return result.sorted()
    }

    init(_ value: CJ, client: WordPressClient) throws {
        id = try WordPressClient.id(value["id"])
        author = try WordPressClient.id(value["author"])
        status = try value.field("status")
        modified = try value.field("modified_gmt")
        date = try value.field("date")
        utc = value["date_gmt"]?.stringValue
        categories = try Self.terms(value["categories"])
        tags = try Self.terms(value["tags"])
        guard let feature = value["featured_media"]?.intValue, feature >= 0,
              let rawTitle = value["title"]?["raw"]?.stringValue, let raw = value["content"]?["raw"]?.stringValue,
              let password = value["password"]?.stringValue,
              let excerpt = value["excerpt"]?["raw"]?.stringValue, let template = value["template"]?.stringValue,
              let format = value["format"]?.stringValue else { throw ComponentAdapterError.invalid }
        image = feature
        title = rawTitle
        body = password.isEmpty ? raw : ""
        link = try client.endpoint.validate(value.field("link")).absoluteString
        editable = author == client.user && ["draft","pending"].contains(status) && password.isEmpty &&
            excerpt.isEmpty && template.isEmpty && format == "standard" &&
            Self.plain(rawTitle,limit:512) && Self.plain(raw,limit:4096) && categories.count <= 20 && tags.count <= 20
        // Hash the exact edit representation, including second-resolution
        // modified_gmt and fields not surfaced by the native editor.
        version = ComponentAdapterHost.digest(try JSONEncoder.sortedComponent(.object([
            "site":.string(try client.endpoint.url().absoluteString),"user":.string(client.user),"post":value
        ])))
    }

    var values: [String:CJ] {
        ["title":.string(String(title.prefix(512))),"body":.string(editable ? body : String(body.prefix(1000))),
         "categories":.string(categories.map(String.init).joined(separator:",")),
         "tags":.string(tags.map(String.init).joined(separator:",")),"image":.string(String(image))]
    }

    var row: CJ {
        var data = values
        data["id"] = .string(id)
        data["author"] = .string(author)
        data["status"] = .string(status)
        data["modified"] = .string(modified)
        data["date"] = .string(date)
        data["link"] = .string(link)
        data["version"] = .string(version)
        data["editable"] = .bool(editable)
        return .object(data)
    }
}
