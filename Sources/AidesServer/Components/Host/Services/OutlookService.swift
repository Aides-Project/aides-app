import AidesCore
import Foundation

enum OutlookService: ServiceAdapter {
    static func route(_ name: String, _ scopes: Set<String>, _ keys: Set<String>,
                      action: String = "read", callers: Set<String> = ["view"]) -> ServiceRoute {
        .init(profile:"outlook",operation:name,action:action,origin:OutlookOAuth.origin,
              endpoint:.official(OutlookOAuth.origin + "/v1.0"),methods:["oauth"],scopes:scopes,
              callers:callers,inputs:keys,requiresResource:false)
    }

    private static let filters: Set<String> = ["folder","keyword","sender","after","before","unread","cursor"]
    static let routes: [ServiceRoute] = [
        route("folders",["mail.list"],[]),
        route("inbox",["mail.list"],filters),
        route("thread",["mail.list"],["id","version"]),
        route("open",["mail.body"],["id","version"]),
        route("change",["mail.organize"],["id","version","change","destination"],action:"update",callers:["view","agent"]),
        route("trash",["mail.trash"],["id","version"],action:"update",callers:["view","agent"]),
        route("find",["mail.list","mail.agent"],filters,callers:["agent"]),
        route("extract",["mail.body","mail.agent"],["id","version"],callers:["agent"]),
        route("refresh",["mail.list","mail.sync"],[],action:"refresh",callers:["automation"]),
        route("snapshot",["mail.list","mail.sync"],[],callers:["widget"])
    ] + composeRoutes

    static func execute(_ session: ServiceSession) async throws -> CJ {
        let mail = try OutlookMail(session)
        if composeRoutes.contains(where:{ $0.operation == session.route.operation }) {
            return try await mail.composeAction()
        }
        guard session.request.selector == nil else { throw ComponentAdapterError.denied }
        switch session.route.operation {
        case "folders": return try await mail.folders()
        case "inbox","find": return try await mail.list()
        case "thread": return try await mail.list(thread:true)
        case "open","extract": return try await mail.open()
        case "change","trash": return try await mail.change()
        case "refresh": return try await mail.refresh()
        case "snapshot": return try await mail.snapshot()
        default: throw ComponentAdapterError.denied
        }
    }
}

extension OutlookMail {
    static func body(_ row: CJ) throws -> (Data, String) {
        guard let text = row["body"]?["content"]?.stringValue, text.utf8.count <= 256 << 10,
              let type = row["body"]?["contentType"]?.text.lowercased(), ["html","text"].contains(type)
        else { throw ComponentAdapterError.invalid }
        return (Data(text.utf8), type == "html" ? "text/html" : "text/plain")
    }

    func open() async throws -> CJ {
        _ = try await selected()
        let row = try await selected(Self.revision + ",subject,body")
        let (bytes, type) = try Self.body(row)
        if session.route.operation == "extract" {
            let text = try ContentHost.plainText(body:bytes,mediaType:type)
            return try .object(["status":.string("ok"),"id":.string(input.field("id")),
                                "version":.string(input.field("version")),"text":.string(String(text.unicodeScalars.prefix(2048)))])
        }
        let preview = try await ContentHost.preview(session.request,source:"Outlook",body:bytes,mediaType:type)
        return .object(["status":.string("ok"),"title":.string(Self.display(row["subject"]?.stringValue)),
                        "contentPreview":preview])
    }

    func change() async throws -> CJ {
        let op = session.route.operation == "trash" ? "trash" : try input.field("change")
        guard (op == "move") == (input["destination"] != nil),
              op != "trash" || session.route.operation == "trash" else { throw ComponentAdapterError.denied }
        let boxes = try await directory()
        let id: String = try resolve("message",input.field("id"))
        var destination: String?, deleted: String?, flag: String?, read: Bool?
        switch op {
        case "star","unstar": flag = op == "star" ? "flagged" : "notFlagged"
        case "read","unread": read = op == "read"
        case "archive": destination = try await folder("archive")
        case "move","trash","restore":
            deleted = try await folder("deleteditems")
            if op == "move" {
                destination = try resolve("folder",input.field("destination"))
                guard destination != deleted else { throw ComponentAdapterError.denied }
            } else if op == "trash" { destination = deleted }
            else { destination = try await folder("inbox") }
        default: throw ComponentAdapterError.denied
        }
        // These Graph actions document no conditional write. Recheck the
        // changeKey and source folder immediately before the only mutation.
        let before = try await selected(Self.summary)
        let prior = try Self.remote(before,"parentFolderId")
        let target = destination ?? prior
        guard let name = boxes.first(where:{ $0["id"] == .string(target) })?["displayName"]?.stringValue,
              op != "restore" || prior == deleted, destination == nil || destination != prior,
              before["isDraft"] == .bool(false) else { throw ComponentAdapterError.conflict }
        var path = ["me","messages",id]
        let command: ServiceCommand
        if let destination {
            command = .post(.object(["destinationId":.string(destination)]))
            path.append("move")
        } else if let read { command = .patch(.object(["isRead":.bool(read)])) }
        else if let flag { command = .patch(.object(["flag":.object(["flagStatus":.string(flag)])])) }
        else { throw ComponentAdapterError.denied }
        let reply = try await session.send(command,path:path,headers:Self.prefer)
        let modified = try OutlookOAuth.json(reply,status:destination == nil ? 200 : 201)
        guard try Self.remote(modified) == id, modified["parentFolderId"] == .string(target) else {
            throw ComponentAdapterError.unknown
        }
        let row = try await message(id,fields:Self.summary,pinned:.string(version(modified)))
        guard let actual = row["isRead"]?.boolValue, let status = row["flag"]?["flagStatus"]?.stringValue,
              read == nil || read == actual, flag == nil || flag == status,
              row["isDraft"] == .bool(false), row["parentFolderId"] == .string(target)
        else { throw ComponentAdapterError.unknown }
        return try .object(["status":.string("verified"), "id":.string(issue("message",id)),
                            "version":.string(version(row)), "unread":.bool(!actual), "starred":.bool(status == "flagged"),
                            "folder":.string(Self.display(name))])
    }
}
