import AidesCore
import Foundation

extension FastmailReader {
    func folderVersion(_ box: CJ, _ state: String) throws -> String {
        let digest = try TaskBasis.fingerprint([box, .string(state)])
        return try refs.issue("folder-version", digest)
    }

    func manageMailbox() async throws -> CJ {
        let id = try refs.resolve("mailbox", input.field("id"))
        let (boxes, state) = try await directory()
        guard let box = boxes.first(where: { $0["id"] == .string(id) }),
              try input["version"] == .string(folderVersion(box, state)) else { throw ComponentAdapterError.conflict }
        guard box["role"] == .null, let rights = box["myRights"] else { throw ComponentAdapterError.denied }
        if session.route.operation == "folderdelete" {
            guard rights["mayDelete"] == .bool(true), box["totalEmails"] == .int(0),
                  boxes.allSatisfy({ $0["parentId"] != nil && $0["parentId"] != .string(id) })
            else { throw ComponentAdapterError.denied }
            _ = try await client.deleteMailbox(id: id, state: state)
            let verify = try await client.get(.mailbox, ids: [id], properties: ["id"])
            guard verify["notFound"] == .array([.string(id)]) else { throw ComponentAdapterError.unknown }
            return .object(["status":.string("verified")])
        }
        let name = try input.field("name")
        guard rights["mayRename"] == .bool(true), name != box["name"]?.stringValue,
              name.utf8.count <= 255, ComponentContentText.safe(name, multiline: false),
              name.trimmingCharacters(in: .whitespacesAndNewlines) == name,
              !name.contains("/"), !name.contains("\\") else { throw ComponentAdapterError.denied }
        _ = try await client.renameMailbox(id: id, state: state, name: name)
        let (after, newState) = try await directory()
        guard let current = after.first(where: { $0["id"] == .string(id) }),
              current["name"] == .string(name), current["parentId"] == box["parentId"],
              current["role"] == .null else { throw ComponentAdapterError.unknown }
        return .object(["status":.string("verified"), "id":.string(try refs.issue("mailbox", id)),
                        "version":.string(try folderVersion(current, newState)), "name":.string(name)])
    }

    func organize() async throws -> CJ {
        let action = try session.route.operation == "trash" ? "trash" : input.field("change")
        guard (action == "trash") == (session.route.operation == "trash"),
              (action == "move") == (input["destination"] != nil) else { throw ComponentAdapterError.denied }
        let (item, state) = try await selected()
        let id = try item.field("id")
        let boxes = try await mailboxes()
        guard var keywords = item["keywords"]?.objectValue, var mailboxIDs = item["mailboxIds"]?.objectValue,
              !mailboxIDs.isEmpty else { throw ComponentAdapterError.invalid }
        let sources = boxes.filter { mailboxIDs[$0["id"]?.text ?? ""] == .bool(true) }
        guard sources.count == mailboxIDs.count else { throw ComponentAdapterError.conflict }

        let patch: [String:CJ]
        switch action {
        case "read", "unread", "star", "unstar":
            let seen = action == "read" || action == "unread"
            let right = seen ? "maySetSeen" : "maySetKeywords"
            guard sources.allSatisfy({ $0["myRights"]?[right] == .bool(true) }) else { throw ComponentAdapterError.denied }
            let key = seen ? "$seen" : "$flagged"
            keywords[key] = action == "read" || action == "star" ? .bool(true) : nil
            patch = ["keywords/" + key: keywords[key] ?? .null]
        case "move", "restore", "archive", "trash":
            // A move must never silently strip labels or remove a second copy.
            guard sources.count == 1, let source = sources.first else {
                return .object(["status":.string("unsupported"), "reason":.string("Multiple mailboxes")])
            }
            guard source["myRights"]?["mayRemoveItems"] == .bool(true),
                  (source["role"] == .string("trash")) == (action == "restore") else {
                throw ComponentAdapterError.denied
            }
            let destination: String
            if action == "move" {
                destination = try refs.resolve("mailbox", input.field("destination"))
            } else {
                destination = try role(action == "restore" ? "inbox" : action, in: boxes)
            }
            guard let target = boxes.first(where: { $0["id"] == .string(destination) }),
                  target["role"] != nil, (target["role"] == .string("trash")) == (action == "trash"),
                  target["myRights"]?["mayAddItems"] == .bool(true) else { throw ComponentAdapterError.denied }
            mailboxIDs = [destination:.bool(true)]
            patch = ["mailboxIds":.object(mailboxIDs)]
        default: throw ComponentAdapterError.denied
        }
        _ = try await client.updateEmail(id: id, state: state, patch: patch)
        let check = try await client.get(.email, ids: [id], properties: Self.revision)
        guard let updated = check["list"]?.list.first, updated["threadId"] == item["threadId"],
              updated["keywords"] == .object(keywords), updated["mailboxIds"] == .object(mailboxIDs)
        else { throw ComponentAdapterError.unknown }
        let current = try await mailboxes()
        return .object(["status":.string("verified"), "id":.string(try refs.issue("email", id)),
                        "version":.string(try refs.version(updated)), "folder":.string(try names(updated, boxes: current)),
                        "unread":.bool(keywords["$seen"] == nil), "starred":.bool(keywords["$flagged"] != nil)])
    }
}
