import AidesCore
import Foundation

extension NotionAPI {
    func required(_ key: String) throws -> String {
        guard let text = input[key]?.stringValue, !text.isEmpty else { throw ComponentAdapterError.invalid }
        return text
    }

    func optional(_ key: String) -> String? {
        guard let value = input[key]?.stringValue, !value.isEmpty else { return nil }
        return value
    }

    func list(_ data: CJ, limit: Int) throws -> ([CJ], String?) {
        guard data["object"] == .string("list"), let values = data["results"]?.arrayValue,
              values.count <= limit, let more = data["has_more"]?.boolValue else {
            throw ComponentAdapterError.invalid
        }
        if !more { return (values, nil) }
        guard let cursor = data["next_cursor"]?.stringValue, (1...2048).contains(cursor.utf8.count),
              cursor.utf8.allSatisfy({ (33...126).contains($0) }) else { throw ComponentAdapterError.invalid }
        return (values, cursor)
    }

    /// Rich text is projected for reading. A replacement is safe only for one
    /// unformatted literal, never a mention, link, formatted run or truncated text.
    func simple(_ rich: CJ?) -> Bool {
        guard let runs = rich?.arrayValue, runs.count <= 1 else { return false }
        guard let run = runs.first else { return true }
        guard run["type"] == .string("text"), let content = run["text"]?["content"]?.stringValue,
              content.utf16.count <= 2000, (run["text"]?["link"] ?? .null) == .null,
              (run["href"] ?? .null) == .null else { return false }
        if let annotations = run["annotations"] {
            guard let fields = annotations.objectValue else { return false }
            return fields.allSatisfy { key, value in
                key == "color" ? value == .string("default") :
                    ["bold","italic","strikethrough","underline","code"].contains(key) && value == .bool(false)
            }
        }
        return true
    }

    struct Tree {
        var rows: [CJ] = []
        var parents: [String:String] = [:]
        var requests = 0
        var bytes = 0
        var partial = false
        var retry: Int?
    }

    func blockRow(_ block: CJ, parent: String, depth: Int) throws -> CJ? {
        let id = try validate(block, "block")
        let key = parent == root ? "page_id" : "block_id"
        guard block["parent"]?["type"] == .string(key), block["parent"]?[key] == .string(parent)
        else { throw ComponentAdapterError.denied }
        let type = try block.field("type")
        if ["child_page","child_database","synced_block","link_to_page","link_preview"].contains(type) {
            return nil
        }
        let known = ["paragraph","heading_1","heading_2","heading_3","bulleted_list_item",
                     "numbered_list_item","to_do","toggle","quote","callout","code",
                     "column_list","column","table","table_row","divider"].contains(type)
        let rich = known ? block[type]?["rich_text"] : nil
        let value = plain(rich)
        let editable = ["paragraph","to_do"].contains(type) && simple(rich)
        let label = type == "to_do" ? (block[type]?["checked"] == .bool(true) ? "☑ " : "☐ ") : ""
        return row(id, title: label + (value.isEmpty ? (known ? type : "unsupported") : value),
                   type: known ? type : "unsupported", version: try block.field("last_edited_time"),
                   value: value, editable: editable, depth: depth)
    }

    /// Follow only the children of visible containers and check the direct
    /// parent on every page. Never follow another page or a synced reference.
    private func walk(_ parent: String, depth: Int, tree: inout Tree) async throws {
        var cursor: String?
        var seen = Set<String>()
        repeat {
            guard tree.requests < 12, depth < 8, tree.parents.count < 200 else {
                tree.partial = true
                return
            }
            var query = [URLQueryItem(name: "page_size", value: "50")]
            if let cursor { query.append(URLQueryItem(name: "start_cursor", value: cursor)) }
            tree.requests += 1
            let data = try await send(["blocks", parent, "children"], query: query)
            let (items, next) = try list(data, limit: 50)
            for block in items {
                guard let item = try blockRow(block, parent: parent, depth: depth) else { continue }
                let id = try item.field("id")
                guard id != root, tree.parents[id] == nil else { throw ComponentAdapterError.conflict }
                tree.bytes += try JSONEncoder().encode(item).count
                guard tree.bytes < 384 << 10, tree.parents.count < 200 else {
                    tree.partial = true
                    return
                }
                tree.parents[id] = parent
                tree.rows.append(item)
                if block["has_children"] == .bool(true), item["type"] != .string("unsupported") {
                    try await walk(id, depth: depth + 1, tree: &tree)
                    if tree.partial { return }
                }
            }
            if let next, !seen.insert(next).inserted { throw ComponentAdapterError.conflict }
            cursor = next
        } while cursor != nil
    }

    func tree() async throws -> Tree {
        var tree = Tree()
        do { try await walk(root, depth: 0, tree: &tree) }
        catch let issue as NotionIssue where !tree.rows.isEmpty && issue.status == "rateLimited" {
            tree.partial = true
            tree.retry = issue.retry
        }
        return tree
    }

    func blocks() async throws -> CJ {
        let page = try await page()
        let tree = try await tree()
        let rows = optional("search").map { search in
            tree.rows.filter { $0["value"]?.text.localizedCaseInsensitiveContains(search) == true }
        } ?? tree.rows
        return result(rows, status: tree.partial ? "partial" : nil, path: resource + " / " + title(page),
                      version: try page.field("last_edited_time"), retry: tree.retry)
    }
}
