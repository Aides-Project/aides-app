import AidesCore
import Foundation

extension OneDrive {
    func ensureVacant(_ name: String, _ parent: Item) async throws {
        let children = try await list(parent)
        guard !children.partial, !children.rows.contains(where:{ FileSaveDisk.folded($0.name) == FileSaveDisk.folded(name) })
        else { throw ComponentAdapterError.conflict }
    }

    /// Resolve the destination again after mutation. Verify the provider's
    /// returned object and the version opened from its live parent.
    func confirm(_ response: CJ, parent: Item, relative: String, name: String,
                 directory: Bool, original: Item? = nil) async throws -> Item {
        let result = try parse(response,parent:parent.id)
        guard result.name.utf8.elementsEqual(name.utf8), result.directory == directory,
              result.tenantHost == parent.tenantHost,
              original == nil || original?.id == result.id && original?.version != result.version,
              try await resolve(relative).id == parent.id,
              try await item(result.id,parent:parent.id).version == result.version else {
            throw ComponentAdapterError.unknown
        }
        return result
    }

    func change() async throws -> CJ {
        let relative: String, parent: Item, name: String, previous: Item?, response: CJ
        if operation == "mkdir" {
            relative = folder
            parent = try await resolve(folder)
            name = try Self.leaf(input.field("name"))
            guard input["folderVersion"] == .string(parent.version) else { throw ComponentAdapterError.conflict }
            try await ensureVacant(name,parent)
            previous = nil
            let body = CJ.object(["name":.string(name),"folder":.object([:]),
                                  "@microsoft.graph.conflictBehavior":.string("fail")])
            response = try checked(await session.send(.post(body),path:path + [parent.id,"children"]),status:201)
        } else {
            let entry = try await selected()
            previous = entry
            guard try input.field("old").utf8.elementsEqual(entry.name.utf8) else {
                throw ComponentAdapterError.conflict
            }
            let patch: CJ
            if operation == "rename" {
                relative = folder
                name = try Self.leaf(input.field("name"))
                parent = try await resolve(folder)
                patch = .object(["name":.string(name)])
            } else {
                guard operation == "move", let target = input["destination"]?.stringValue,
                      target != folder, !target.components(separatedBy:"/").contains(entry.id)
                else { throw ComponentAdapterError.denied }
                relative = target
                name = entry.name
                parent = try await resolve(target)
                guard input["destinationVersion"] == .string(parent.version) else { throw ComponentAdapterError.conflict }
                patch = .object(["parentReference":.object(["id":.string(parent.id)])])
            }
            try await ensureVacant(name,parent)
            guard try await item(entry.id,parent:entry.parent).version == entry.version else {
                throw ComponentAdapterError.conflict
            }
            response = try checked(await session.send(.patch(patch),path:path + [entry.id],headers:["If-Match":entry.etag]))
        }
        let resultItem = try await confirm(response,parent:parent,relative:relative,name:name,
                                           directory:previous?.directory ?? true,original:previous)
        return result([resultItem.row(relative)],version:resultItem.version,status:"verified",directory:relative)
    }
}
