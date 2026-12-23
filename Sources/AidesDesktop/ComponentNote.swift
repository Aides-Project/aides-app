import AidesCore
import CryptoKit
import Foundation

extension ComponentClient {
    func noteSource(for view: ComponentJSON) -> ComponentJSON? {
        guard view.text("kind") == "view", let id = view["connector"],
              let connector = bindings.first(where: { $0["id"] == id }),
              connector["apple"]?.text("profile") == "apple.notes" else { return nil }
        return connector
    }

    func notePage(_ binding: ComponentJSON) async throws -> ComponentPage {
        let response = try await pageRequest("page", binding: binding)
        let item = installations.first { $0["id"] == binding["installation"] }
        let page = try ComponentPage(response["page"] ?? .null, tables: item?["locales"]?.objectValue ?? [:],
                                     preferences: componentPreferences)
        guard page.localized, page.copy.tables["en"]?["ui.notes.get"] != nil, page.sources.isEmpty,
              page.editor == nil else { throw ComponentPage.Invalid.unsupported }
        return page
    }
}

/// No action can substitute a page default, a row from another query or a
/// form string for the revision and handle returned by this folder.
enum ComponentNoteAction: String, CaseIterable {
    case list, search, get, open, create, update, append

    var review: Bool { self == .open || self == .create || self == .update || self == .append }
    var template: ComponentJSON {
        switch self {
        case .list: return .object(["offset": .string("$state.offset"), "limit": .number(10)])
        case .search: return Self.list.template.updating("query", .string("$state.query"))
        case .get: return .object(["id": .string("$state.id")])
        case .open: return Self.get.template.updating("currentTitle", .string("$state.currentTitle"))
        case .create: return .object(["text": .string("$state.text")])
        case .update, .append:
            return Self.open.template.updating("revision", .string("$state.revision"))
                .updating("text", .string(self == .append ? "$state.extra" : "$state.text"))
        }
    }

    @MainActor
    func enabled(_ client: ComponentClient, binding: ComponentJSON, page: ComponentPage? = nil) -> Bool {
        guard let connector = client.noteSource(for: binding), let source = connector["apple"],
              let version = connector["version"]?.intValue, source["revision"]?.intValue == version,
              UUID(uuidString: source.text("device")) != nil, !source.text("label").trimmed.isEmpty,
              connector.strings("resources").contains("apple"), source.strings("actions").contains(rawValue),
              let op = client.nativeHostOperation(.object(["operation": .string(rawValue)]), page: binding),
              let route = AppleRoute.resolve(op, caller: "view"), route.profile == "apple.notes",
              route.requiresApproval == review,
              let schema = op["input"]?["properties"]?.objectValue,
              let expected = template.objectValue, expected.keys.allSatisfy({ schema[$0] != nil })
        else { return false }
        guard let page else { return true } // Candidate only, before fetching the page.
        guard let action = page.action(rawValue) else { return false }
        return action.text("operation") == rawValue && action["input"] == template
    }

    func accepts(_ response: ComponentJSON, request: ComponentJSON,
                 source: ComponentJSON, input: ComponentJSON) throws -> Bool {
        guard review, response.text("status") == "waiting", response["approval"] == request,
              response["executionDevice"] == source["apple"]?["device"],
              let detail = response["review"],
              let route = AppleRoute.resolve(profile: "apple.notes", operation: rawValue),
              detail.strings("effects") == route.effects.sorted(),
              let preview = OperationReview(summary: response.text("summary"), detail: detail),
              preview.operation == rawValue, preview.resources == [source["apple"]?.text("label") ?? ""]
        else { return false }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let bytes = try encoder.encode(input)
        let hash = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        let arguments = String(decoding: bytes, as: UTF8.self) + "\nSHA-256 " + hash
        return arguments.utf8.elementsEqual(preview.arguments.utf8)
    }
}

struct ComponentNoteSummary: Equatable, Identifiable {
    let id: String
    let title: String
    let modified: Date

    init(_ row: ComponentJSON, detail: Bool = false) throws {
        guard row.objectValue?.count == (detail ? 7 : 3), (1...1024).contains(row.fieldID.utf8.count),
              let title = row["title"]?.stringValue, title.utf8.count <= 1024,
              let modified = try? Date(row.text("modified"), strategy: .iso8601)
        else { throw ServerError.invalidResponse }
        id = row.fieldID
        self.title = title
        self.modified = modified
    }

    var identity: ComponentJSON { .object(["id": .string(id), "currentTitle": .string(title)]) }
}

struct ComponentNote {
    let summary: ComponentNoteSummary
    let revision: String
    let text: String
    let writable: Bool
    let truncated: Bool

    init(_ result: ComponentJSON, selected: ComponentNoteSummary) throws {
        summary = try ComponentNoteSummary(result, detail: true)
        guard summary.id.utf8.elementsEqual(selected.id.utf8),
              let revision = result["revision"]?.stringValue, revision.utf8.count == 64,
              let text = result["text"]?.stringValue, text.utf8.count <= AppleNoteText.limit,
              let writable = result["writable"]?.boolValue, let truncated = result["truncated"]?.boolValue
        else { throw ServerError.invalidResponse }
        self.revision = revision
        self.text = text
        self.truncated = truncated
        self.writable = writable && !truncated
    }

    func input(_ action: ComponentNoteAction, draft: String) -> ComponentJSON? {
        guard writable, action == .append || (action == .update && draft != text),
              AppleNoteText.accepts(draft, appendingTo: action == .append ? text : nil) else { return nil }
        return summary.identity.updating("revision", .string(revision)).updating("text", .string(draft))
    }
}
