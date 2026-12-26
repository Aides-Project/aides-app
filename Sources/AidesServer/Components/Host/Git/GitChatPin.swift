import AidesCore
import Darwin
import Foundation

/// A per-invocation handoff. Never accept the HEAD or a directory identity
/// from the component output, and never run status or diff a second time.
actor GitChatCapture {
    private(set) var pin: GitChatPin?

    func record(_ repo: GitRead, action: GitQuery.Action, result: CJ) {
        pin = try? GitChatPin(repo, action: action, result: result)
    }
}

struct GitChatPin: Codable, Sendable {
    let identity: String
    let head: String
    let action: String
    let digest: String
    private let branch: String?
    private let directories: [String:String]
    private let stamps: [String:String]

    static func matches(_ execution: CJ?) -> Bool {
        execution?["adapter"] == .string("host") && execution?["capability"] == .string("command") &&
            execution?["profile"]?["id"] == .string("git")
    }

    static func covers(_ execution: CJ?) -> Bool {
        matches(execution) && (execution?["action"] == .string("status") || execution?["action"] == .string("diff"))
    }

    init(_ repo: GitRead, action: GitQuery.Action, result: CJ) throws {
        let snapshot = repo.snapshot
        let denied = ComponentAdapterError.denied
        guard let root = snapshot.directories[""], action == .status || action == .diff,
              snapshot.stamps[".git/HEAD"] != nil else { throw denied }
        identity = root
        head = repo.head
        self.action = action.rawValue
        digest = LocalImport.digest(try JSONEncoder.sortedComponent(result))
        var paths = [".git/HEAD"]
        let bytes = try Data(contentsOf: snapshot.root.appending(path: ".git/HEAD"))
        if repo.branch == "HEAD" {
            guard !repo.head.isEmpty, bytes == Data((repo.head + "\n").utf8) else { throw denied }
            branch = nil
        } else {
            let reference = "refs/heads/" + repo.branch
            guard GitQuery.valid(repo.branch), bytes == Data(("ref: " + reference + "\n").utf8) else { throw denied }
            branch = repo.branch
            let path = ".git/" + reference
            if snapshot.stamps[path] != nil {
                // Never follow a second symbolic ref.
                guard !repo.head.isEmpty, try Data(contentsOf: snapshot.root.appending(path: path)) ==
                    Data((repo.head + "\n").utf8) else { throw denied }
            } else {
                // Packed and unborn branches: a new loose ref wins over the
                // packed file, so its continued absence must also be checked.
                paths.append(".git/packed-refs")
            }
            paths.append(path)
        }
        directories = snapshot.directories.filter { key, _ in
            key.isEmpty || paths.contains { $0.hasPrefix(key + "/") }
        }
        stamps = snapshot.stamps.filter { paths.contains($0.key) }
    }

    func validate(request: ContextRequest, operation: ComponentContextRead, state: ServerState) throws {
        let binding = operation.binding.id
        guard request.basis?.target.provider.isLocal == true,
              Self.covers(operation.descriptor["execution"]),
              operation.descriptor["execution"]?["action"] == .string(action),
              state.components.settings[binding]?["directoryID"] == .string(identity),
              let path = state.components.directories[binding] else { throw ComponentAdapterError.denied }
        try verify(folder: URL(fileURLWithPath: path, isDirectory: true))
    }

    /// Inspect just the pinned file metadata through non-following descriptors.
    /// In particular, a large packed-refs file is never read on a card refresh.
    func verify(folder: URL) throws {
        let conflict = ComponentAdapterError.conflict
        try ChatAttachmentFiles.withDirectory(in: folder) { root in
            guard try ComponentFilePin.directoryID(root) == identity else { throw conflict }
            func verifyPath(_ path: String) throws {
                var parent = dup(root)
                guard parent >= 0 else { throw conflict }
                defer { close(parent) }
                let parts = path.split(separator: "/").map(String.init)
                var key = ""
                for part in parts.dropLast() {
                    key = key.isEmpty ? part : key + "/" + part
                    let child = openat(parent, part, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                    if child < 0 {
                        guard errno == ENOENT, directories[key] == nil, stamps[path] == nil else { throw conflict }
                        return
                    }
                    close(parent)
                    parent = child
                    guard try ComponentFilePin.directoryID(parent) == directories[key] else { throw conflict }
                }
                var info = stat()
                guard let name = parts.last else { throw conflict }
                if fstatat(parent, name, &info, AT_SYMLINK_NOFOLLOW) != 0 {
                    guard errno == ENOENT, stamps[path] == nil else { throw conflict }
                    return
                }
                guard info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
                      stamps[path]?.hasPrefix(GitSnapshot.metadataStamp(info) + ":") == true else { throw conflict }
            }
            guard stamps[".git/HEAD"] != nil else { throw conflict }
            try verifyPath(".git/HEAD")
            if let branch {
                guard GitQuery.valid(branch) else { throw conflict }
                let path = ".git/refs/heads/" + branch
                if stamps[path] == nil { try verifyPath(".git/packed-refs") }
                try verifyPath(path)
            }
        }
    }

    func checkPath(_ value: CJ, field: String) throws {
        guard field == (action == "status" ? "items.path" : "path"),
              let path = value.stringValue, path == "[sensitive]" || Self.safe(path) else {
            throw ComponentAdapterError.denied
        }
    }

    private static func safe(_ path: String) -> Bool {
        GitQuery.valid(path) && !GitQuery.sensitive(path) && !path.contains("\\") &&
            !path.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) ||
                $0.properties.generalCategory == .format } &&
            (try? AgentProjection.publicResult(.string(path))) == .string(path)
    }

    func check(_ result: CJ, declaration: ChatSummaryDeclaration) throws {
        let denied = ComponentAdapterError.denied
        guard declaration.action == nil, digest == LocalImport.digest(try JSONEncoder.sortedComponent(result))
        else { throw denied }
        let fields = Set(declaration.fields)
        if action == "status" {
            guard fields.isSubset(of: ["items.path", "items.index", "items.worktree", "items.previous"]),
                  result["head"] == .string(head), let items = result["items"]?.arrayValue else { throw denied }
            for item in items {
                guard let path = item["path"], let previous = item["previous"]?.stringValue,
                      previous.isEmpty || (path != .string("[sensitive]") && Self.safe(previous)) else { throw denied }
                try checkPath(path, field: "items.path")
            }
        } else {
            guard action == "diff", fields.isSubset(of: ["path", "kind", "text"]),
                  let path = result["path"], let text = result["text"]?.stringValue,
                  (path == .string("[sensitive]")) == (result["kind"] == .string("sensitive")),
                  text.isEmpty || result["kind"] == .string("text") else { throw denied }
            try checkPath(path, field: "path")
        }
    }
}
