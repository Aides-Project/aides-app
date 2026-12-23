import AidesCore
import Darwin
import Foundation

extension ComponentClient {
    // Legacy optional transfers still offer bounded text previews. Only a
    // dedicated View operation with a required continuation offers saving.
    func copyOperation(_ action: ComponentJSON, page: ComponentJSON) -> Bool {
        guard let op = nativeHostOperation(action,page:page),
              op["execution"]?["capability"] == .string("file"), op["execution"]?["action"] == .string("read"),
              op["execution"]?["profile"] == nil, op.strings("availability") == ["view"],
              op.strings("effects") == ["read"] else { return false }
        return op["input"]?.strings("required").contains("transfer") == true &&
            op["output"]?.strings("required").contains("transfer") == true
    }
}

/// All component-supplied data is a reference to a host selection. A local
/// destination can only be created in native code, after displaying this item.
struct ComponentFileCopy: Identifiable, Sendable {
    enum Failure: ComponentDiskFailure { case failed, limit, conflict, denied, unknown }
    typealias Disk = ComponentFileDisk<Failure>
    let id = UUID()
    let epoch, host, device: UUID
    let name, digest: String
    let size: Int
    let metadata: ComponentJSON

    static func selected(_ action: ComponentJSON, page: ComponentPage, fields: ComponentJSON,
                         data: [String: ComponentJSON], fileList: (ComponentJSON) -> Bool) throws -> ComponentJSON {
        func pickers(_ nodes:[ComponentJSON]) -> [ComponentJSON] {
            nodes.flatMap { node in
                (node.text("type") == "picker" ? [node] : []) + pickers(node.items("children"))
            }
        }
        let choices = pickers(page.controls).filter {
            $0.strings("fields").first == "handle" && action["input"]?["handle"] == .string("$state." + $0.fieldID)
        }
        guard action["input"]?.flag("transfer") == true,
              choices.count == 1, let picker = choices.first,
              let source = page.sources.first(where: { $0.fieldID == picker.text("source") }), fileList(source),
              let handle = fields[picker.fieldID]?.stringValue, handle.wholeMatch(of:/[0-9a-f]{64}/) != nil,
              let rows = data[source.fieldID]?["items"]?.arrayValue else { throw Failure.denied }
        let selected = rows.filter { $0["handle"] == .string(handle) }
        guard selected.count == 1, let item = selected.first else { throw Failure.denied }
        return item
    }

    init(_ value: ComponentJSON, selected: ComponentJSON, epoch: UUID, host: UUID, device: UUID) throws {
        guard value["preview"] == nil, value.text("kind") == "external",
              ["handle","name","size","kind","mediaType"].allSatisfy({ value[$0] == selected[$0] }),
              ["digest","transfer","handle"].allSatisfy({ value.text($0).wholeMatch(of:/[0-9a-f]{64}/) != nil }),
              let size = value["size"]?.intValue, (0...1 << 30).contains(size),
              value.text("name").utf8.elementsEqual(selected.text("name").utf8) else { throw Failure.denied }
        name = value.text("name")
        try ComponentFilePin.validate(name)
        self.epoch = epoch
        self.host = host
        self.device = device
        self.size = size
        digest = value.text("digest")
        metadata = value
    }

    /// The folder identity and the sole approved leaf stay on this Mac.
    struct Destination: Sendable {
        let folder: ComponentFilePin
        let copy: UUID
        let url: URL

        fileprivate init(_ item: ComponentFileCopy, folder: URL) throws {
            guard folder.isFileURL, folder.host().map({ $0.isEmpty || $0 == "localhost" }) ?? true else { throw Failure.denied }
            self.folder = try ComponentFilePin.choose(folder,directory:true)
            copy = item.id
            url = folder.appending(path:item.name)
        }

        func access<T>(for item: ComponentFileCopy, protected: [String], _ body: (Int32) throws -> T) throws -> T {
            try Task.checkCancellation()
            guard copy == item.id, !folder.root.pathComponents.dropFirst().contains(where: {
                $0.hasPrefix(".") || $0.unicodeScalars.contains { $0.properties.isBidiControl || CharacterSet.controlCharacters.contains($0) }
            }) else { throw Failure.denied }
            let path = folder.root.standardizedFileURL.resolvingSymlinksInPath().path.lowercased() + "/"
            for root in protected {
                let blocked = URL(fileURLWithPath:root).standardizedFileURL.resolvingSymlinksInPath().path.lowercased() + "/"
                guard !path.hasPrefix(blocked), !blocked.hasPrefix(path) else { throw Failure.denied }
            }
            return try folder.withParent { parent in
                var info = stat(), volume = statfs()
                guard fstat(parent,&info) == 0, info.st_uid == getuid(), info.st_mode & 0o022 == 0,
                      fstatfs(parent,&volume) == 0, volume.f_flags & UInt32(MNT_LOCAL) != 0 else { throw Failure.denied }
                try Disk.vacant(item.name,in:parent)
                return try body(parent)
            }
        }
    }

    func choose(_ folder: URL, protected: [String]) throws -> Destination {
        let selection = try Destination(self,folder:folder)
        try selection.access(for:self,protected:protected) { _ in }
        return selection
    }

    @MainActor func save(to destination: Destination, server: ServerClient,
                         check: @MainActor () throws -> [String],
                         progress: @escaping @MainActor @Sendable (Int, Int) async throws -> Void) async throws {
        guard server.requests != nil, server.credential?.deviceID == device else { throw Failure.denied }
        _ = try check()
        guard destination.copy == id else { throw Failure.denied }
        let proof = ComponentJSON.object(["device":.string(device.uuidString),"host":.string(host.uuidString),
            "handle":.string(metadata.text("handle")),"transfer":.string(metadata.text("transfer")),
            "size":.number(Double(size)),"digest":.string(digest),"name":.string(name)])
        // Recheck the host grant before opening a local file. Only a fresh
        // second check after full readback can authorize the exclusive rename.
        let preflight:ComponentJSON = try await server.post(["components","file-confirm"],body:proof.updating("preflight",.bool(true)))
        guard preflight.flag("checked") else { throw Failure.denied }
        let draft = try destination.access(for:self,protected:check()) { try Disk.Draft(parent:$0) }
        defer { draft.discard() }
        try await server.streamComponentFile(metadata,limit:1 << 30,host:host,
            consume:{ bytes in
                try destination.folder.withParent { _ in try draft.write(bytes) }
            },
            progress:{ try await progress($0,$1) })
        let verified = try await verify(draft)
        _ = try check()
        let result:ComponentJSON = try await server.post(["components","file-confirm"],body:proof)
        guard result.flag("confirmed") else { throw Failure.denied }
        // No suspension between rechecking the live UI/connection and rename.
        try destination.access(for:self,protected:check()) { parent in
            try draft.install(parent:parent,name:name,verified:verified,replacing:nil)
        }
    }

    @concurrent private func verify(_ draft:Disk.Draft) async throws -> String {
        try draft.verify(size:size,digest:digest)
    }
}
