import AidesCore
import Foundation

extension WebDAVClient {
    func destination() throws -> WebDAVPath {
        let planned = try WebDAVPath(input.field("destination"))
        guard planned != path else { throw ComponentAdapterError.conflict }
        _ = try session.endpoint().url(segments:remote(planned))
        return planned
    }

    func changesReview() throws -> String {
        let operation = session.route.operation
        if operation == "mkdir" { return "MKCOL " + path.text.debugDescription }
        let target = try destination()
        let tag = try expectedTag()
        return "\(operation.uppercased()) \(path.text.debugDescription) · If-Match \(tag) → \(target.text.debugDescription) · Overwrite F"
    }

    func change() async throws -> CJ {
        let operation = session.route.operation
        let target: WebDAVPath
        let response: ServiceResponse
        let original: WebDAVEntry?
        if operation == "mkdir" {
            target = path
            original = nil
            try await nextcloud?.requireParent(target)
            try await vacant(target)
            response = try await session.send(.mkcol,path:remote(path),headers:["If-None-Match":"*"])
        } else {
            target = try destination()
            let item = try await existing(path)
            original = item
            if let nextcloud {
                try await nextcloud.requireParent(target)
                if operation == "move" { try await nextcloud.requireParent(path, movingFrom: true) }
                _ = try await nextcloud.selected(path, etag: item.etag)
                let mismatch = "\"aides-\(UUID().uuidString)\""
                let probe = try await session.send(.head, path: remote(path), headers: ["If-Match":mismatch], limit: 0)
                guard probe.status == 412 else { throw ComponentAdapterError.conflict }
            }
            try await vacant(target)
            let command: ServiceCommand = operation == "copy" ? .copy(to:remote(target)) : .move(to:remote(target))
            response = try await session.send(command,path:remote(path),headers:["If-Match":item.etag])
        }
        // A partial write cannot be treated as a completed move. Never retry
        // either side, even when the server returns one or more success rows.
        if response.status == 207 {
            _ = try response.multistatus(on:session.endpoint())
            throw ComponentAdapterError.unknown
        }
        try response.requireSuccess()
        guard response.status == 201 else { throw ComponentAdapterError.unknown }
        let item = try await find(target,depth:0).selfItem
        if let original {
            guard item.kind == "file", item.size == original.size,
                  !item.etag.isEmpty else { throw ComponentAdapterError.unknown }
            if operation == "move" {
                try await vacant(path)
            } else {
                _ = try await existing(path)
            }
        } else if item.kind != "folder" { throw ComponentAdapterError.unknown }
        if agent {
            _ = try ContentUse.screen(item.path.text)
            _ = try ContentUse.screen(item.etag)
        }
        return .object(result("verified",rows:[item.row],path:target))
    }
}
