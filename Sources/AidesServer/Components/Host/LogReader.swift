import AidesCore
import CryptoKit
import Foundation

/// Process-local, authenticated positions. No open file, observation task,
/// partial log text or line cache survives a request. Re-check the current
/// scope and the live pin on every call, including after a follow pause.
struct LogReader: Sendable {
    struct Selection: Codable {
        let name: String
        let identity: String
    }

    struct Cursor: Codable {
        let handle: String
        let query: String
        let position: LogWindow.Position
        let size: Int
        let anchor: String
    }

    struct Reference: Codable {
        let selection: Selection
        let version: String
        let number: Int
        let range: Range<Int>
        let digest: String
    }

    private struct Envelope<T: Codable>: Codable {
        var issued: Date
        var value: T
    }

    private static let secret = SymmetricKey(size: .bits256)
    private let key: SymmetricKey
    private let grant: ComponentFileGrant

    init(scope: HostFileScope, grant: ComponentFileGrant) throws {
        guard grant.resource == scope.resource, grant.installation == scope.installation, grant.area == scope.area,
              grant.binding == nil || grant.binding == scope.binding,
              grant.metric == nil, grant.actions.contains("read"), grant.actions.isSubset(of: ["read","list"]),
              grant.pin.name != nil || grant.actions.contains("list"),
              scope.device == scope.target, grant.target == nil || grant.target == scope.target else {
            throw ComponentAdapterError.denied
        }
        self.grant = grant
        var keyScope = scope
        // The sole approved bridge is a view line reference, never an
        // original file handle, directory reference or an arbitrary range.
        if scope.caller == "agent" { keyScope.caller = "view" }
        let context = try TaskBasis.fingerprint(keyScope) + TaskBasis.fingerprint(grant.pin)
        key = HKDF<SHA256>.deriveKey(inputKeyMaterial: Self.secret, info: Data(context.utf8), outputByteCount: 32)
    }

    private func seal<T: Codable>(_ value: T) throws -> String {
        let data = try JSONEncoder().encode(Envelope(issued: .now, value: value))
        guard let bytes = try AES.GCM.seal(data, using: key, authenticating: Data(String(describing: T.self).utf8)).combined
        else { throw ComponentAdapterError.failed }
        return bytes.base64EncodedString()
    }

    private func open<T: Codable>(_ token: String, as type: T.Type, renewing: Bool = false) throws -> T {
        guard token.utf8.count <= 2048, let bytes = Data(base64Encoded: token), bytes.base64EncodedString() == token,
              let sealed = try? AES.GCM.SealedBox(combined: bytes),
              let data = try? AES.GCM.open(sealed, using: key, authenticating: Data(String(describing: type).utf8)),
              let item = try? JSONDecoder().decode(Envelope<T>.self, from: data),
              renewing || (0..<600).contains(-item.issued.timeIntervalSinceNow) else { throw ComponentAdapterError.denied }
        return item.value
    }

    /// ComponentFilePin versions include dev:ino:generation before size,
    /// mtime and ctime. Only this profile tolerates append between reads.
    private func identity(_ pin: ComponentFilePin) throws -> String {
        guard let fields = pin.version?.split(separator: ":"), fields.count == 8 else { throw ComponentAdapterError.conflict }
        return fields.prefix(3).joined(separator: ":")
    }

    private func live(_ name: String) throws -> ComponentFilePin {
        let original = grant.pin
        guard original.name == nil || original.name == name else { throw ComponentAdapterError.denied }
        return try FileSaveDisk.checked {
            try ComponentFilePin.validate(name)
            let parent = try ComponentFilePin.choose(original.root, directory: true)
            guard parent.identity == original.identity else { throw ComponentAdapterError.conflict }
            return try parent.withParent { try parent.child(name, at: $0) }
        }
    }

    func list(_ input: CJ) throws -> CJ {
        guard let fields = input.objectValue, Set(fields.keys).isSubset(of: ["offset","limit","resource"]),
              let offset = (input["offset"] ?? .int(0)).intValue, let limit = (input["limit"] ?? .int(100)).intValue,
              (0...10_000).contains(offset), (1...200).contains(limit) else { throw ComponentAdapterError.invalid }
        let pin = grant.pin
        let names: [String]
        if let name = pin.name {
            guard try identity(live(name)) == identity(pin) else { throw ComponentAdapterError.conflict }
            names = [name]
        } else {
            names = try FileSaveDisk.checked {
                try pin.withParent { _ in }
                let list = try ChatAttachmentFiles.list(in: pin.root).filter {
                    !$0.hasSuffix("/") && (try? ComponentFilePin.validate($0)) != nil
                }
                guard Set(list.map(FileSaveDisk.folded)).count == list.count else { throw ComponentAdapterError.conflict }
                try pin.withParent { _ in }
                return list
            }
        }
        let rows = try names.dropFirst(offset).prefix(limit).map { name -> CJ in
            try Task.checkCancellation()
            let selected = try Selection(name: name, identity: identity(live(name)))
            return try .object(["name": .string(name), "handle": .string(seal(selected))])
        }
        return .object(["items": .array(rows), "more": .bool(offset + rows.count < names.count),
                        "offset": .int(offset + rows.count)])
    }

    /// H1 checks the full stamp on each block. If an append races the
    /// snapshot, retry only within the original extent and only while the
    /// exact same pinned leaf is growing. Approval reads never use this.
    private func chunk(_ snapshot: ComponentFilePin, _ range: Range<Int>) throws -> Data {
        var current = snapshot
        for _ in 0..<3 {
            try Task.checkCancellation()
            if let data = try? current.chunk(range) { return data }
            guard let name = current.name else { throw ComponentAdapterError.conflict }
            let later = try live(name)
            guard try identity(later) == identity(snapshot), later.size > current.size else {
                throw ComponentAdapterError.conflict
            }
            current = later
        }
        throw ComponentAdapterError.conflict
    }

    private func anchor(_ pin: ComponentFilePin, size: Int, position: LogWindow.Position) throws -> String {
        // Check the old EOF as well as the continuation boundary: copytruncate
        // can regrow beyond a paused cursor without changing the inode.
        var data = Data()
        for end in Set([min(128,size), position.offset, size]).sorted() where end > 0 {
            data.append(try chunk(pin, max(0,end - 128)..<end))
        }
        return ComponentAdapterHost.digest(data)
    }

    private func stop(_ status: String) -> CJ {
        .object(["items": .array([]), "status": .string(status), "partial": .bool(false),
                 "more": .bool(false), "cursor": .string("")])
    }

    func page(_ input: CJ) throws -> CJ {
        let keys: Set<String> = ["handle","mode","cursor","limit","level","source","keyword","from","to","resource"]
        guard let fields = input.objectValue, Set(fields.keys).isSubset(of: keys),
              let mode = (input["mode"] ?? .string("first")).stringValue, ["first","next","tail"].contains(mode),
              (mode == "next") == (input["cursor"] != nil),
              let handle = input["handle"]?.stringValue else { throw ComponentAdapterError.invalid }
        let query = try LogFilter(input)
        let queryKey = try TaskBasis.fingerprint(query)
        let handleKey = ComponentAdapterHost.digest(Data(handle.utf8))
        var previous: Cursor?
        if mode == "next" {
            let cursor = try open(input.field("cursor"), as: Cursor.self)
            guard cursor.query == queryKey, cursor.handle == handleKey else { throw ComponentAdapterError.denied }
            previous = cursor
        }
        // A still-live, matching cursor may extend an active reader.
        let selected = try open(handle, as: Selection.self, renewing: previous != nil)
        let pin = try live(selected.name)
        guard try identity(pin) == selected.identity else { return stop("rotated") }
        return try FileSaveDisk.checked {
            if let prior = previous {
                guard pin.size >= prior.size,
                      try anchor(pin, size: prior.size, position: prior.position) == prior.anchor else {
                    return stop("truncated")
                }
            }
            let start = mode == "tail" ? max(0, pin.size - LogWindow.capacity) : 0
            let position = previous?.position ?? .init(offset: start)
            let span = position.offset..<(position.offset + min(LogWindow.capacity, pin.size - position.offset))
            let bytes = try chunk(pin, span)
            let window = try LogWindow(bytes: bytes, position: position, size: pin.size, filter: query,
                                       tail: mode == "tail" ? query.limit : nil)
            let cursor = try Cursor(handle: handleKey, query: queryKey, position: window.next, size: pin.size,
                                    anchor: anchor(pin, size: pin.size, position: window.next))
            let entries = try window.rows.map { entry -> CJ in
                let row = entry.line
                var ref = ""
                if entry.number > 0, !row.message.isEmpty, row.message != "[redacted]",
                   row.message.utf8.count <= 2048, (try? ContentUse.screen(row.message)) != nil, let version = pin.version {
                    let slice = (entry.range.lowerBound - position.offset)..<(entry.range.upperBound - position.offset)
                    ref = try seal(Reference(selection: selected, version: version, number: entry.number,
                                             range: entry.range, digest: ComponentAdapterHost.digest(bytes[slice])))
                }
                return .object(["line": .int(entry.number), "time": .string(row.time), "level": .string(row.level),
                    "source": .string(row.source), "message": .string(row.message), "reference": .string(ref)])
            }
            return try .object(["items": .array(entries), "more": .bool(window.more), "partial": .bool(window.partial),
                                "status": .string("ok"), "cursor": .string(seal(cursor))])
        }
    }

    func summary(_ input: CJ) throws -> CJ {
        guard let name = grant.pin.name else { throw ComponentAdapterError.denied }
        guard let fields = input.objectValue, Set(fields.keys).isSubset(of: ["window","resource"]),
              let count = (input["window"] ?? .int(100)).intValue, (1...200).contains(count) else {
            throw ComponentAdapterError.invalid
        }
        let pin = try live(name)
        guard try identity(pin) == identity(grant.pin) else { throw ComponentAdapterError.conflict }
        let start = max(0, pin.size - LogWindow.capacity)
        let bytes = try FileSaveDisk.checked { try chunk(pin, start..<pin.size) }
        let result = try LogWindow(bytes: bytes, position: .init(offset: start), size: pin.size,
                                   filter: LogFilter(.object([:])), tail: count)
        // Do not present a lower bound as an exact count.
        guard !result.next.discarding, result.rows.count == count || start == 0 &&
                result.rows.count == result.next.number - 1 else { throw ComponentAdapterError.limit }
        let errors = result.rows.count { ["error","fatal"].contains($0.line.level) }
        return .object(["items": .array([.object(["errors": .int(errors), "asOf": .string(Date.now.ISO8601Format())])])])
    }

    func excerpt(_ input: CJ) throws -> CJ {
        guard let fields = input.objectValue, Set(fields.keys).isSubset(of: ["reference","resource"]),
              let token = input["reference"]?.stringValue else { throw ComponentAdapterError.invalid }
        let ref = try open(token, as: Reference.self)
        let pin = try live(ref.selection.name)
        guard pin.version == ref.version, ref.number > 0 else { throw ComponentAdapterError.conflict }
        let data = try FileSaveDisk.checked { try pin.chunk(ref.range) }
        guard ref.digest == ComponentAdapterHost.digest(data), let line = LogLine(data) else {
            throw ComponentAdapterError.conflict
        }
        return try .object(["line": .int(ref.number), "message": .string(ContentUse.screen(line.message))])
    }
}
