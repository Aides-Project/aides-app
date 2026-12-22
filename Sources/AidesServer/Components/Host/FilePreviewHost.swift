import AidesCore
import Foundation

/// A read-only projection, never a path, staged document or transfer grant.
enum FilePreviewHost {
    static func execute(_ request: HostRequest) async throws -> CJ {
        guard request.caller == "view", request.action == "preview", request.capability == "file"
        else { throw ComponentAdapterError.denied }
        guard let input = request.input.objectValue, Set(input.keys).isSubset(of:["handle","resource","compare","page"]),
              let selection = input["handle"], let token = selection.stringValue ?? selection["handle"]?.stringValue,
              input["compare"] == nil || input["compare"]?.stringValue != nil,
              let page = (input["page"] ?? .int(1)).intValue, page > 0
        else { throw ComponentAdapterError.invalid }
        let scope = try await HostFiles.scope(request)
        let file = try await HostFileVault.shared.resolve(token,scope:scope,action:"read")
        // A v4 action can pass the entire $result.file from a format
        // operation. A caller-supplied name, digest or type has no authority.
        let descriptor = try stagedDescriptor(selection,token:token,file:file)
        let old = input["compare"]?.stringValue
        let projection: CJ
        if let old {
            guard page == 1 else { throw ComponentAdapterError.invalid }
            let previous = try await HostFileVault.shared.resolve(old,scope:scope,action:"read")
            let before = try await readText(previous.name) { try await HostFiles.read(request,handle:old,limit:$0) }
            let text = try await readText(file.name) { try await HostFiles.read(request,handle:token,limit:$0) }
            projection = try difference(before,text,original:previous.name)
        } else {
            projection = try await project(name:file.name, page:page, token:token, check:request.check) {
                try await HostFiles.read(request,handle:token,limit:$0)
            }
        }
        // Check pins again after parsing and before returning any pixels/text.
        for key in [token, old].compactMap({ $0 }) {
            _ = try await HostFiles.stream(request,handle:key,limit:0,range:0..<0) { _ in }
        }
        var fields = file.metadata(token).objectValue ?? [:]
        fields.removeValue(forKey:"handle")
        fields["preview"] = projection
        fields["file"] = descriptor
        try await request.check()
        return .object(fields)
    }

    static func stagedDescriptor(_ selection:CJ, token:String, file:HostFile) throws -> CJ? {
        guard selection.objectValue != nil else { return nil }
        guard case .staged(_,let digest) = file.source else { throw ComponentAdapterError.denied }
        let expected = file.metadata(token,digest:digest)
        guard expected == selection else { throw ComponentAdapterError.denied }
        return expected
    }

    /// A trusted service can feed an immutable, verified attachment directly
    /// to the same renderer. The projection never grants file access.
    static func project(name: String, page: Int, token: String,
                        check: @escaping @Sendable () async throws -> Void,
                        read: @escaping @Sendable (Int) async throws -> Data) async throws -> CJ {
        try await check()
        let ext = (name as NSString).pathExtension.lowercased()
        if ["png","jpg","jpeg","pdf"].contains(ext) {
            guard page > 0, page == 1 || ext == "pdf",
                  let server = Bundle.main.executableURL else { throw ComponentAdapterError.invalid }
            return try await FormatCapacity.shared.withSlot {
                let data = try await read(FormatRegistration.maxBytes)
                let job = FormatInvocation(previewHandle:token,type:ext == "jpg" ? "jpeg" : ext,page:page)
                let directory = server.resolvingSymlinksInPath().deletingLastPathComponent()
                return try await job.run([data],directory:directory,check:check).result
            }
        }
        guard page == 1 else { throw ComponentAdapterError.invalid }
        let text = try await readText(name, read:read)
        if ["csv","tsv"].contains(ext) { return try table(text,separator:ext == "csv" ? "," : "\t") }
        return .object(["type":.string("text"),"text":.string(text)])
    }

    private static func readText(_ name:String, read:(Int) async throws -> Data) async throws -> String {
        let ext = (name as NSString).pathExtension.lowercased()
        guard ["txt","md","csv","tsv","json","xml","log","yaml","yml","diff","patch"].contains(ext)
        else { throw ComponentAdapterError.unavailable }
        return try await plainText(read(128 << 10))
    }

    static func plainText(_ bytes:Data) throws -> String {
        guard let raw = String(data:bytes,encoding:.utf8), raw.unicodeScalars.allSatisfy({
            [9,10,13].contains($0.value) || (!CharacterSet.controlCharacters.contains($0) &&
                !(0x202a...0x202e).contains($0.value) && !(0x2066...0x2069).contains($0.value))
        }) else { throw ComponentAdapterError.invalid }
        return raw.replacingOccurrences(of:"\r\n",with:"\n").replacingOccurrences(of:"\r",with:"\n")
    }

    static func difference(_ before:String, _ after:String, original:String) throws -> CJ {
        func lines(_ text:String) throws -> [String] {
            let parts = text.split(separator:"\n",maxSplits:512,omittingEmptySubsequences:false)
            guard parts.count <= 512 else { throw ComponentAdapterError.limit }
            return parts.map(String.init)
        }
        let changes = try lines(after).difference(from:lines(before))
        let rows = changes.map { change -> CJ in
            switch change {
            case let .insert(offset,value,_):
                .object(["op":.string("+"),"line":.int(offset+1),"text":.string(value)])
            case let .remove(offset,value,_):
                .object(["op":.string("-"),"line":.int(offset+1),"text":.string(value)])
            }
        }
        return .object(["type":.string("diff"),"original":.string(original),"changes":.array(rows)])
    }

    /// Strict CSV records with embedded line breaks and doubled quotes.
    /// Reject over-limit or malformed data instead of silently clipping cells.
    static func table(_ text:String, separator:Character) throws -> CJ {
        var rows = [CJ](), cells = [CJ](), cell = ""
        var quoted = false, closed = false
        func finish(_ newline:Bool) throws {
            guard cells.count < 24, cell.utf8.count <= 4096 else { throw ComponentAdapterError.limit }
            cells.append(.string(cell))
            cell = ""
            closed = false
            if newline {
                guard rows.count < 100 else { throw ComponentAdapterError.limit }
                rows.append(.array(cells))
                cells = []
            }
        }
        for ch in text {
            if quoted {
                if ch == "\"" { closed = true; quoted = false }
                else { cell.append(ch) }
            } else if ch == "\"" {
                guard closed || cell.isEmpty else { throw ComponentAdapterError.invalid }
                if closed { cell.append(ch) }
                closed = false
                quoted = true
            } else if ch == "\n" || ch == separator {
                try finish(ch == "\n")
            } else {
                guard !closed else { throw ComponentAdapterError.invalid }
                cell.append(ch)
            }
        }
        guard !quoted else { throw ComponentAdapterError.invalid }
        if !text.isEmpty && !text.hasSuffix("\n") { try finish(true) }
        return .object(["type":.string("table"),"rows":.array(rows)])
    }
}
