import AidesCore
import Foundation

struct GitQuery: Sendable {
    enum Action: String, Sendable {
        case summary, status, history, branches, diff, stage, commit
        var write: Bool { self == .stage || self == .commit }
    }

    let action: Action
    let paths: [String]
    let message: String
    let from: String
    let to: String
    let limit: Int
    let staged: Bool

    init(action: String, input: CJ) throws {
        guard let operation = Action(rawValue: action), let fields = input.objectValue else {
            throw ComponentAdapterError.invalid
        }
        self.action = operation
        var allowed: Set<String> = ["resource"]
        switch operation {
        case .history: allowed.formUnion(["path","from","to","limit"])
        case .diff: allowed.formUnion(["path","from","to","staged"])
        case .stage, .commit:
            allowed.formUnion(["path","paths"])
            if operation == .commit { allowed.insert("message") }
        default: break
        }
        guard Set(fields.keys).isSubset(of: allowed),
              fields.allSatisfy({ ["paths","limit","staged"].contains($0.key) || $0.value.stringValue != nil }),
              input["limit"] == nil || input["limit"]?.intValue != nil,
              input["staged"] == nil || input["staged"] == .bool(true) || input["staged"] == .bool(false)
        else { throw ComponentAdapterError.invalid }
        limit = input["limit"]?.intValue ?? 20
        staged = input["staged"] == .bool(true)
        from = input["from"]?.text ?? ""
        to = input["to"]?.text ?? ""
        message = input["message"]?.text ?? ""
        guard (1...50).contains(limit), !staged || (from.isEmpty && to.isEmpty),
              [from,to].allSatisfy({ $0.isEmpty || Self.objectID($0) }),
              operation != .commit || (!message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
                message.utf8.count <= 2048 && !message.filter({ $0 != "\n" }).unicodeScalars.contains(where: CharacterSet.controlCharacters.contains))
        else { throw ComponentAdapterError.invalid }
        if let batch = input["paths"] {
            guard input["path"] == nil, batch.arrayValue != nil, batch.strings.count == batch.list.count else {
                throw ComponentAdapterError.invalid
            }
            paths = batch.strings
        } else if let path = input["path"]?.stringValue, !path.isEmpty {
            paths = [path]
        } else { paths = [] }
        guard paths.count <= 32, Set(paths).count == paths.count, paths.allSatisfy(Self.valid),
              !paths.isEmpty || (!operation.write && operation != .diff) else { throw ComponentAdapterError.invalid }
        if operation != .diff, paths.contains(where: Self.sensitive) { throw ComponentAdapterError.denied }
    }

    static func objectID(_ value: String) -> Bool {
        (value.utf8.count == 40 || value.utf8.count == 64) &&
            value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    static func valid(_ path: String) -> Bool {
        !path.isEmpty && path.utf8.count <= 900 && !path.contains("\0") &&
            path.split(separator: "/", omittingEmptySubsequences: false).allSatisfy {
                !["", ".", "..", ".git"].contains($0.lowercased()) && $0.utf8.count <= 255
            }
    }

    static func sensitive(_ path: String) -> Bool {
        path == "[sensitive]" || path.lowercased().split(separator: "/").contains { part in
            part.hasPrefix(".env") || part.hasPrefix("id_rsa") || part.hasPrefix("id_ed25519") ||
            ["secret","credential","password","private_key","access_token"].contains(where: part.contains) ||
            [".ssh",".aws",".npmrc",".netrc",".gnupg",".gitconfig",".kube",".pypirc"].contains(String(part)) ||
            [".key",".pem",".p12",".pfx",".keystore",".keychain-db"].contains(where: part.hasSuffix)
        }
    }
}

struct GitChange: Sendable {
    let path: String
    let previous: String
    let index: String
    let worktree: String

    var projected: CJ {
        let hidden = GitQuery.sensitive(path) || GitQuery.sensitive(previous)
        let label = hidden ? "[sensitive]" : [index, worktree, path].filter { !$0.isEmpty }.joined(separator: " ")
        return .object(["path":.string(hidden ? "[sensitive]" : path), "label":.string(label), "index":.string(index),
                        "worktree":.string(worktree), "previous":.string(hidden ? "" : previous)])
    }
}

struct GitRead: Sendable {
    let snapshot: GitSnapshot
    let tool: GitTool
    let alias: String
    let head: String
    let branch: String
    let changes: [GitChange]
    let reason: String

    init(snapshot: GitSnapshot, alias: String, check: @escaping @Sendable () async throws -> Void) async throws {
        self.snapshot = snapshot
        self.alias = alias
        let git = GitTool(root: snapshot.root, check: check)
        tool = git
        let listing = try await git.run(["ls-files","--stage","-z"], limit: 2 << 20)
        guard listing.split(separator: 0).allSatisfy({ $0.starts(with: "100".utf8) }) else {
            throw ComponentAdapterError.denied
        }
        let data = try await git.run(["status","--porcelain=v2","--branch","-z","--untracked-files=all",
                                      "--ignore-submodules=all","--renames"])
        guard let text = String(data: data, encoding: .utf8) else { throw ComponentAdapterError.invalid }
        var rows = text.split(separator: "\0").makeIterator()
        var oid: String?, name: String?, result: [GitChange] = []
        var conflict = false
        while let row = rows.next() {
            if row.hasPrefix("# branch.oid ") {
                oid = String(row.dropFirst(13))
            } else if row.hasPrefix("# branch.head ") {
                name = String(row.dropFirst(14))
            } else if row.hasPrefix("? ") {
                result.append(.init(path: String(row.dropFirst(2)), previous: "", index: "", worktree: "?"))
            } else if let type = row.first, "12u".contains(type) {
                let fields = type == "1" ? 8 : type == "2" ? 9 : 10
                let parts = row.split(separator: " ", maxSplits: fields, omittingEmptySubsequences: false)
                guard parts.count == fields+1, parts[1].count == 2 else { throw ComponentAdapterError.invalid }
                if type == "u" { conflict = true }
                var previous = ""
                if type == "2" {
                    guard let old = rows.next() else { throw ComponentAdapterError.invalid }
                    previous = String(old)
                }
                let x = String(parts[1].prefix(1)), y = String(parts[1].suffix(1))
                result.append(.init(path: String(parts[fields]), previous: previous,
                                    index: x == "." ? "" : x, worktree: y == "." ? "" : y))
            } else if !row.hasPrefix("# ") { throw ComponentAdapterError.invalid }
        }
        guard let oid, let name, oid == "(initial)" || GitQuery.objectID(oid) else { throw ComponentAdapterError.invalid }
        guard result.count <= 2_000 else { throw ComponentAdapterError.limit }
        head = oid == "(initial)" ? "" : oid
        branch = name == "(detached)" ? "HEAD" : name
        changes = result
        if name == "(detached)" { reason = "detached" }
        else if conflict { reason = "conflict" }
        else if snapshot.policy.restricted { reason = "policy" }
        else if snapshot.policy.identity == nil { reason = "identity" }
        else { reason = "" }
    }

    func read(_ query: GitQuery) async throws -> CJ {
        switch query.action {
        case .summary, .status:
            var result: [String:CJ] = ["repository":.string(alias),"branch":.string(branch),"count":.int(changes.count)]
            if query.action == .status {
                result["head"] = .string(head)
                result["clean"] = .bool(changes.isEmpty)
                result["reason"] = .string(reason)
                result["items"] = .array(changes.flatMap { change -> [CJ] in
                    guard !change.previous.isEmpty, change.index == "R" || change.worktree == "R" else {
                        return [change.projected]
                    }
                    let old = GitChange(path: change.previous, previous: "",
                                        index: change.index == "R" ? "D" : "",
                                        worktree: change.worktree == "R" ? "D" : "")
                    return [change.projected, old.projected]
                })
            }
            return .object(result)
        case .branches:
            let data = try await tool.run(["for-each-ref","--format=%(refname:strip=2)%00%(objectname)","refs/heads/"])
            let items = try String(decoding: data, as: UTF8.self).split(separator: "\n").map { row -> CJ in
                let pair = row.split(separator: "\0")
                guard pair.count == 2, GitQuery.objectID(String(pair[1])) else { throw ComponentAdapterError.invalid }
                return .object(["branch":.string(String(pair[0])),"commit":.string(String(pair[1]))])
            }
            return .object(["items":.array(items)])
        case .history, .diff:
            for id in [query.from, query.to] where !id.isEmpty {
                guard id.utf8.count == (snapshot.policy.sha256 ? 64 : 40),
                      try await tool.run(["cat-file", "-t", id]) == Data("commit\n".utf8) else {
                    throw ComponentAdapterError.invalid
                }
            }
            if query.action == .diff { return try await diff(query) }
            if head.isEmpty && query.to.isEmpty { return .object(["items":.array([])]) }
            let end = query.to.isEmpty ? head : query.to
            let range = query.from.isEmpty ? end : query.from + ".." + end
            let data = try await tool.run(["log","-z","--format=%H%x00%cI%x00%s","-n",String(query.limit),
                                           range,"--"] + query.paths)
            var fields = String(decoding: data, as: UTF8.self).split(separator: "\0", omittingEmptySubsequences: false)
                .dropLast().makeIterator()
            var items = [CJ]()
            while let oid = fields.next() {
                guard GitQuery.objectID(String(oid)), let date = fields.next(), let subject = fields.next() else {
                    throw ComponentAdapterError.invalid
                }
                items.append(.object(["commit":.string(String(oid)), "date":.string(String(date)),
                                      "subject":.string(String(subject.prefix(500)))]))
            }
            return .object(["items":.array(items)])
        case .stage, .commit: throw ComponentAdapterError.denied
        }
    }

    private func diff(_ query: GitQuery) async throws -> CJ {
        guard let path = query.paths.first else { throw ComponentAdapterError.invalid }
        func result(_ kind: String, _ text: String = "") -> CJ {
            .object(["path":.string(kind == "sensitive" ? "[sensitive]" : path),"kind":.string(kind),"text":.string(text)])
        }
        if GitQuery.sensitive(path) { return result("sensitive") }
        if !query.staged && query.from.isEmpty && query.to.isEmpty,
           let size = snapshot.sizes[path], size > 1 << 20 { return result("large") }
        let flags = ["--no-color","--no-ext-diff","--no-textconv","--no-renames","--ignore-submodules=all"]
        var command = ["diff"] + flags
        var codes: Set<Int32> = [0]
        if !query.from.isEmpty {
            command += [query.from, query.to.isEmpty ? head : query.to]
        } else if !query.to.isEmpty {
            command = ["show","--format=","--first-parent"] + flags + [query.to]
        } else if query.staged { command.append("--cached") }
        else if changes.contains(where: { $0.path == path && $0.worktree == "?" }) {
            command += ["--no-index"]
            codes.insert(1)
        }
        // Literal pathspecs still expand directories. Authorize a single
        // byte-exact path, even if only one descendant happens to have changed.
        if codes.contains(1) {
            guard snapshot.stamps[path] != nil else { throw ComponentAdapterError.denied }
            command += ["--","/dev/null","./" + path]
        } else {
            let names = try await tool.run(command + ["--name-only","-z","--",path])
            guard names.isEmpty || names == Data((path + "\0").utf8) else { throw ComponentAdapterError.denied }
            command += ["--",path]
        }
        let data: Data
        do { data = try await tool.run(command, limit: 128 << 10, codes: codes) }
        catch ComponentAdapterError.limit { return result("large") }
        guard let text = String(data: data, encoding: .utf8), !text.contains("\0"),
              !text.contains("\nBinary files ") else { return result("binary") }
        if !text.isEmpty {
            guard text.hasPrefix("diff --git "), !text.contains("\ndiff --git "),
                  text.split(separator: "\n").first.map({ !GitQuery.sensitive(String($0)) }) == true else {
                throw ComponentAdapterError.denied
            }
        }
        return result("text", text)
    }
}
