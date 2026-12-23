import AidesCore
import Foundation

extension OneDrive {
    static let fragment = 320 * 1024
    enum UploadSource { case localFile, approvedCopy }

    func source() async throws -> HostFile {
        let local = try file()
        let scope = try await HostFiles.scope(local)
        let source = try await HostFileVault.shared.resolve(input.field("handle"),scope:scope,action:"read")
        guard source.size > 0, source.size <= Self.byteLimit else { throw ComponentAdapterError.limit }
        guard try Self.leaf(input.field("name")).utf8.elementsEqual(source.name.utf8),
              try input.field("digest").wholeMatch(of:/[0-9a-f]{64}/) != nil else {
            throw ComponentAdapterError.conflict
        }
        try await HostFiles.check(local,file:source)
        return source
    }

    static func expiry(_ row: CJ) throws -> Date {
        let raw = try row.field("expirationDateTime")
        guard let date = (try? Date(raw,strategy:.iso8601)) ??
                (try? Date(raw,strategy:.iso8601.time(includingFractionalSeconds:true))), date > .now
        else { throw ComponentAdapterError.unavailable }
        return date
    }

    /// An interrupted PUT is not a reason to send the bytes again. Ask
    /// the same session for its exact remaining range. A missing session or
    /// ambiguous range leaves the receipt unknown, even on the last frame.
    func submit(_ data: Data, to sessionInfo: CJ, parent: Item, source: UploadSource) async throws -> CJ {
        let url = try sessionInfo.field("uploadUrl")
        let host = try Self.ticketHost(url,upload:true,tenant:parent.tenantHost)
        var expiry = try Self.expiry(sessionInfo), offset = 0, probes = 0
        let deadline = ContinuousClock.now + .seconds(180)
        while offset < data.count {
            let end = min(offset + Self.fragment,data.count)
            if source == .localFile { _ = try await self.source() }
            guard expiry > .now, ContinuousClock.now < deadline,
                  try await resolve(folder).version == parent.version else {
                throw ComponentAdapterError.conflict
            }
            try await session.check()
            let headers = ["Content-Range":"bytes \(offset)-\(end-1)/\(data.count)"]
            let reply: ServiceResponse
            do {
                reply = try await session.transport.ticket(url,hosts:[host],method:"PUT",headers:headers,
                                                            body:data.subdata(in:offset..<end),limit:128 << 10,
                                                            beforeWrite:session.check)
            } catch let error as ServiceTransportError where error == .connection || error == .timeout {
                // A cross-location copy fits in one frame. Never retry it.
                guard source == .localFile, probes < 2 else { throw ComponentAdapterError.unknown }
                probes += 1
                try await session.check()
                let state = try checked(await session.transport.ticket(url,hosts:[host],limit:16384,
                                                                        beforeWrite:session.check))
                expiry = try Self.expiry(state)
                if state["nextExpectedRanges"] == .array([.string("\(end)-")]), end < data.count {
                    offset = end
                } else if state["nextExpectedRanges"] != .array([.string("\(offset)-")]) {
                    throw ComponentAdapterError.unknown
                }
                continue
            }
            try await session.check()
            if [409,412].contains(reply.status) {
                session.rejectSpecializedMutation()
                throw ComponentAdapterError.conflict
            }
            if end == data.count { return try checked(reply,status:201) }
            let progress = try checked(reply,status:202)
            expiry = try Self.expiry(progress)
            guard progress["nextExpectedRanges"] == .array([.string("\(end)-")]) else {
                throw ComponentAdapterError.unknown
            }
            offset = end
        }
        throw ComponentAdapterError.unknown
    }

    func upload() async throws -> CJ {
        let source = try await source(), digest = try input.field("digest")
        let bytes = try await HostFiles.read(file(),handle:input.field("handle"),limit:Self.byteLimit)
        guard bytes.count == source.size, ComponentAdapterHost.digest(bytes) == digest else {
            throw ComponentAdapterError.conflict
        }
        let parent = try await resolve(folder)
        guard input["folderVersion"] == .string(parent.version) else { throw ComponentAdapterError.conflict }
        let uploaded = try await createFile(bytes, name:source.name, parent:parent, source:.localFile)
        return result([uploaded.item.row(folder)],version:uploaded.item.version,status:"verified",digest:uploaded.digest)
    }

    func createFile(_ data: Data, name: String, parent: Item, source: UploadSource) async throws -> (item: Item, digest: String) {
        try await ensureVacant(name,parent)
        let response = try await session.beginOneDriveUpload(drive:drive,parent:parent.id,name:name)
        let submitted = try await submit(data,to:checked(response),parent:parent,source:source)
        let uploaded = try await confirm(submitted,parent:parent,relative:folder,name:name,directory:false)
        // Verify only the just-created item under the same short-lived grant.
        guard uploaded.size == data.count else { throw ComponentAdapterError.unknown }
        let confirmed = try await bytes(uploaded)
        guard confirmed == data, try await resolve(folder).id == parent.id else { throw ComponentAdapterError.unknown }
        return (uploaded, ComponentAdapterHost.digest(confirmed))
    }
}
