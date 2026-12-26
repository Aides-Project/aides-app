import AidesCore
import Foundation

extension GraphTaskAPI {
    func write() async throws -> CJ {
        guard scope.canWrite, ["create","edit","complete","reopen","delete"].contains(scope.operation)
        else { throw ComponentAdapterError.denied }
        let version = try scope.version(await list())
        let changes: [String:CJ]
        let id: String
        if scope.operation == "create" {
            guard input["listVersion"] == .string(version) else { throw ComponentAdapterError.conflict }
            changes = try GraphTask.changes(input,previous:nil)
            let reply = try await send(.post(.object(changes)),tasks,[],nil)
            try reply.requireSuccess()
            guard let created = try? OutlookOAuth.json(reply,status:201),
                  let item = try? GraphTask.identifier(created.field("id")) else { throw ComponentAdapterError.unknown }
            id = item
        } else {
            let previous = try await current(version)
            id = previous.id
            switch scope.operation {
            case "delete":
                let reply = try await send(.delete,tasks + [id],[],nil)
                try reply.requireSuccess()
                guard reply.status == 204, reply.body.isEmpty else { throw ComponentAdapterError.unknown }
                do {
                    let missing = try await fetch(id)
                    guard missing.status == 404,
                          let code = try ComponentJSONDocument.decode(missing.body,path:"provider")["error"]?["code"]?.stringValue,
                          ["ErrorItemNotFound","itemNotFound","Request_ResourceNotFound"].contains(code),
                          try await scope.version(list()) == version else { throw ComponentAdapterError.unknown }
                } catch { throw ComponentAdapterError.unknown }
                return receipt(id,deleted:true)
            case "edit":
                changes = try GraphTask.changes(input,previous:previous)
            case "complete":
                guard !previous.completed else { throw ComponentAdapterError.conflict }
                changes = ["status":.string("completed")]
            case "reopen":
                guard previous.completed else { throw ComponentAdapterError.conflict }
                changes = ["status":.string("notStarted")]
            default: throw ComponentAdapterError.denied
            }
            let reply = try await send(.patch(.object(changes)),tasks + [id],[],nil)
            try reply.requireSuccess()
            guard let updated = try? OutlookOAuth.json(reply), updated["id"] == .string(id) else {
                throw ComponentAdapterError.unknown
            }
        }
        // Never search by title. A completion can produce another task with
        // the same title, and a moved original can disappear from this list.
        do {
            let result = try GraphTask(OutlookOAuth.json(await fetch(id)))
            guard result.id == id else { throw ComponentAdapterError.unknown }
            try result.verify(changes)
            return receipt(id,deleted:false)
        } catch { throw ComponentAdapterError.unknown }
    }

    private func receipt(_ id: String, deleted: Bool) -> CJ {
        .object(["resource":.string(scope.resource),"id":.string(id),"status":.string(deleted ? "deleted" : "verified")])
    }
}
