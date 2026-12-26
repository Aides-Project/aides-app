import AidesCore
import Darwin
import Foundation

/// A private local handle. Only a bounded inventory and opaque version cross the session.
struct DeviceFolder: Sendable {
    enum Failure: Error { case unsafe, changed, limit }
    let url: URL
    let rootStamp: String
    let grant: FolderGrant

    init(restoring url:URL,stamp:String,grant:FolderGrant,protected:[String]) throws {
        let fd = try Self.openRoot(url,protected)
        defer { close(fd) }
        var st = stat()
        guard fstat(fd,&st) == 0, Self.stamp(st) == stamp else { throw Failure.changed }
        self.rootStamp = stamp
        self.url = url
        self.grant = grant
    }

    init(url:URL,workspace:UUID,device:UUID,chat:Chat,protected:[String],offset:Int = 0,version:UUID = UUID()) throws {
        guard offset >= 0, offset <= 4096, FileAction.leaf(url.lastPathComponent) else { throw Failure.unsafe }
        let fd = try Self.openRoot(url,protected)
        defer { close(fd) }
        var root = stat()
        guard fstat(fd,&root) == 0 else { throw Failure.unsafe }
        rootStamp = Self.stamp(root)
        self.url = url
        let (entries, more) = try Self.inventory(fd, volume: root.st_dev, offset: offset)
        grant = FolderGrant(version:version,workspace:workspace,device:device,area:chat.areaID,project:chat.projectID,
                            label:url.lastPathComponent,listing:entries,offset:offset,more:more)
        guard try JSONEncoder().encode(grant).count < 80_000 else { throw Failure.limit }
    }

    private static func inventory(_ fd: Int32, volume: dev_t, offset: Int) throws -> ([FileEntry], Bool) {
        let names = try Self.names(fd).sorted()
        let entries = try names.dropFirst(offset).prefix(64).compactMap { name -> FileEntry? in
            guard var entry = Self.entry(fd,name,volume:volume) else { return nil }
            if entry.directory {
                let child = openat(fd,name,O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                guard child >= 0 else { return nil }
                defer { close(child) }
                var info = stat()
                guard fstat(child,&info) == 0, Self.stamp(info) == entry.stamp else { throw Failure.changed }
                // Only report collisions with visible source names, never the contents of subfolders.
                entry.conflicts = names.dropFirst(offset).prefix(64).filter {
                    var target = stat()
                    return fstatat(child,$0,&target,AT_SYMLINK_NOFOLLOW) == 0
                }
            }
            return entry
        }
        return (entries, names.count > offset + 64)
    }

    func page(_ probe: FolderPageProbe, protected: [String], ledger: URL) throws -> FolderPage {
        guard probe.query.matches(grant) else { throw Failure.changed }
        let fd = try Self.openRoot(url, protected)
        defer { close(fd) }
        var root = stat()
        guard fstat(fd, &root) == 0, Self.stamp(root) == rootStamp else { throw Failure.changed }
        let (entries, more) = try Self.inventory(fd, volume: root.st_dev, offset: probe.query.offset)
        let response = FolderPage(probe: probe, entries: entries, more: more)
        guard try JSONEncoder().encode(response).count < 80_000 else { throw Failure.limit }
        if probe.rechecking != nil {
            try FolderPageReceipts(ledger).record(response)
        }
        return response
    }

    private static func openRoot(_ url:URL,_ protected:[String]) throws -> Int32 {
        let path = url.path
        guard url.isFileURL, path != "/", !path.split(separator:"/").contains(".."),
              !protected.contains(where: { value in
                  let root = URL(fileURLWithPath:value).standardizedFileURL.resolvingSymlinksInPath().path.lowercased()
                  let actual = url.standardizedFileURL.resolvingSymlinksInPath().path.lowercased()
                  return root == actual || root.hasPrefix(actual + "/") || actual.hasPrefix(root + "/")
              }) else { throw Failure.unsafe }
        let fd = open(path,O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        var info = stat()
        guard fd >= 0, fstat(fd,&info) == 0, info.st_uid == getuid(), info.st_mode & 0o022 == 0 else {
            if fd >= 0 { close(fd) }
            throw Failure.unsafe
        }
        return fd
    }

    private static func names(_ fd:Int32) throws -> [String] {
        let copy = dup(fd)
        guard copy >= 0, let stream = fdopendir(copy) else {
            if copy >= 0 { close(copy) }
            throw Failure.unsafe
        }
        defer { closedir(stream) }
        var result = [String]()
        var count = 0
        while let record = readdir(stream) {
            count += 1
            guard count <= 4096 else { throw Failure.limit }
            let length = Int(record.pointee.d_namlen)
            let name = withUnsafeBytes(of:record.pointee.d_name) { String(bytes:$0.prefix(length),encoding:.utf8) }
            if let name, FileAction.leaf(name) { result.append(name) }
        }
        return result
    }

    private static func stamp(_ st:stat) -> String {
        var parts = "\(st.st_dev):\(st.st_ino):\(st.st_birthtimespec.tv_sec):\(st.st_birthtimespec.tv_nsec)"
        if st.st_mode & S_IFMT == S_IFREG {
            parts += ":\(st.st_size):\(st.st_mtimespec.tv_sec):\(st.st_mtimespec.tv_nsec):\(st.st_ctimespec.tv_sec):\(st.st_ctimespec.tv_nsec)"
        }
        return LocalImport.digest(Data(parts.utf8))
    }

    private static func entry(_ root:Int32,_ name:String,volume:dev_t) -> FileEntry? {
        var st = stat()
        guard FileAction.leaf(name), fstatat(root,name,&st,AT_SYMLINK_NOFOLLOW) == 0,
              st.st_dev == volume, st.st_uid == getuid() else { return nil }
        let directory = st.st_mode & S_IFMT == S_IFDIR
        guard directory || st.st_mode & S_IFMT == S_IFREG && st.st_nlink == 1 else { return nil }
        return FileEntry(name,stamp:stamp(st),directory:directory)
    }

    struct Receipt: Codable {
        var result: FileOutcome
        var stamp: String?
        var digest: String?
    }

    func execute(_ ticket: FileTicket, index:Int, payload:Data?, protected:[String], ledger:URL) throws -> (Receipt,Data?) {
        let b = ticket.basis
        guard ticket.status == .dispatched, ticket.approver != nil, ticket.dispatch != nil,
              b.workspace == grant.workspace, b.target == grant.device, b.resource == grant.id,
              b.generation == grant.version, b.expires > .now, b.steps.indices.contains(index),
              ticket.outcomes.firstIndex(of:.ready) == index else { throw Failure.unsafe }
        try Task.checkCancellation()
        let step = b.steps[index]
        guard FileAction.leaf(step.name), step.folder.map(FileAction.leaf) != false, !step.conflict else { throw Failure.unsafe }
        let fd = try Self.openRoot(url,protected)
        defer { close(fd) }
        var info = stat()
        guard fstat(fd,&info) == 0, Self.stamp(info) == rootStamp else { throw Failure.changed }
        try FileManager.default.createDirectory(at:ledger,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
        let key = LocalImport.digest(Data([b.workspace,b.target,b.id,step.id].map(\.uuidString).joined().utf8))
        let file = ledger.appending(path:key)
        let unknown = Receipt(result:.unknown)
        if FileManager.default.fileExists(atPath:file.path) {
            let prior = try JSONDecoder().decode(Receipt.self,from:Data(contentsOf:file))
            if prior.result != .done { return (prior,nil) }
            if b.action == .read { return (unknown,nil) }
            if b.action != .list {
                let folder = step.folder.map { openat(fd,$0,O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC) } ?? fd
                defer { if folder != fd && folder >= 0 { close(folder) } }
                guard folder >= 0, let stamp = prior.stamp, Self.entry(folder,step.name,volume:info.st_dev)?.stamp == stamp
                else { return (unknown,nil) }
            }
            return (prior,nil)
        }
        try JSONEncoder().encode(unknown).write(to:file,options:.withoutOverwriting)
        func finish(_ result:FileOutcome,_ stamp:String? = nil,_ data:Data? = nil) throws -> (Receipt,Data?) {
            let receipt = Receipt(result:result,stamp:stamp,digest:data.map { LocalImport.digest($0) })
            try JSONEncoder().encode(receipt).write(to:file,options:.atomic)
            return (receipt,b.action == .read ? data : nil)
        }
        let volume = info.st_dev
        func listed(_ item: FileEntry) throws -> Bool {
            if let id = b.inventoryPage {
                return try FolderPageReceipts(ledger).contains(item, page: id, caller: b.caller, grant: grant)
            }
            return grant.listing.contains(item)
        }
        if let source = step.source {
            guard !source.directory, try listed(source), Self.entry(fd,source.name,volume:volume) == source
            else { return try finish(.failed) }
        }
        switch b.action {
        case .list: return try finish(.done)
        case .read:
            guard let source = step.source, source.name == step.name else { return try finish(.failed) }
            let handle = openat(fd,source.name,O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            guard handle >= 0 else { return try finish(.failed) }
            defer { close(handle) }
            var st = stat()
            guard fstat(handle,&st) == 0, Self.stamp(st) == source.stamp, st.st_size <= 65536 else { return try finish(.failed) }
            var bytes = Data(count:Int(st.st_size))
            let n = bytes.withUnsafeMutableBytes { Darwin.read(handle,$0.baseAddress,$0.count) }
            guard n == st.st_size, fstat(handle,&st) == 0, Self.stamp(st) == source.stamp else { return try finish(.failed) }
            return try finish(.done,nil,bytes)
        case .folder:
            guard mkdirat(fd,step.name,0o700) == 0 else { return try finish(errno == EEXIST ? .skipped : .failed) }
        case .save:
            guard let payload, step.name.lowercased().hasSuffix(".md"), payload.count <= 65536,
                  payload.count == b.bytes, LocalImport.digest(payload) == b.digest else { return try finish(.failed) }
            let temp = ".aides-" + UUID().uuidString
            let h = openat(fd,temp,O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC,0o600)
            guard h >= 0 else { return try finish(.failed) }
            var st = stat(), path = stat()
            func ours() -> Bool {
                fstat(h,&st) == 0 && fstatat(fd,temp,&path,AT_SYMLINK_NOFOLLOW) == 0 &&
                    path.st_ino == st.st_ino && path.st_dev == st.st_dev && st.st_nlink == 1
            }
            defer { if ours() { unlinkat(fd,temp,0) }; close(h) }
            let n = payload.withUnsafeBytes { Darwin.write(h,$0.baseAddress,$0.count) }
            var verify = Data(count:payload.count)
            guard n == payload.count, fsync(h) == 0,
                  verify.withUnsafeMutableBytes({ pread(h,$0.baseAddress,$0.count,0) }) == n, verify == payload,
                  ours(), !Task.isCancelled, b.expires > .now else { return try finish(.failed) }
            guard renameatx_np(fd,temp,fd,step.name,UInt32(RENAME_EXCL)) == 0 else { return try finish(errno == EEXIST ? .skipped : .failed) }
            guard fstatat(fd,step.name,&path,AT_SYMLINK_NOFOLLOW) == 0, path.st_ino == st.st_ino else { return (unknown,nil) }
        case .rename,.organize:
            guard let source = step.source else { return try finish(.failed) }
            var target = fd
            defer { if target != fd && target >= 0 { close(target) } }
            if b.action == .organize {
                guard let folder = step.folder, FileAction.leaf(folder) else { return try finish(.failed) }
                let parentRecord = ledger.appending(path:b.id.uuidString + ".parent")
                let expected: String
                if let parent = step.parent {
                    guard parent.name == folder, parent.directory, try listed(parent) else { return try finish(.failed) }
                    expected = parent.stamp
                } else if let existing = try? String(contentsOf:parentRecord,encoding:.utf8) {
                    expected = existing
                } else {
                    guard mkdirat(fd,folder,0o700) == 0, let created = Self.entry(fd,folder,volume:volume) else { return try finish(.failed) }
                    expected = created.stamp
                    try Data(expected.utf8).write(to:parentRecord,options:.withoutOverwriting)
                }
                target = openat(fd,folder,O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                var st = stat()
                guard target >= 0, fstat(target,&st) == 0, Self.stamp(st) == expected else { return try finish(.failed) }
            }
            guard Self.entry(fd,source.name,volume:volume) == source, !Task.isCancelled, b.expires > .now else { return try finish(.failed) }
            guard renameatx_np(fd,source.name,target,step.name,UInt32(RENAME_EXCL)) == 0 else {
                return try finish(errno == EEXIST ? .skipped : .failed)
            }
            return try finish(.done,Self.entry(target,step.name,volume:volume)?.stamp)
        }
        return try finish(.done,Self.entry(fd,step.name,volume:volume)?.stamp,payload)
    }
}
