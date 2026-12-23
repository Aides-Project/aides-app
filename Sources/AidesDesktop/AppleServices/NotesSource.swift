import AidesCore
import Foundation

struct NotesSource: Sendable, Equatable {
    let scope: NotesScope
    let names: [String]
    let shared: Bool

    var label: String {
        // Preserve both ends of a long breadcrumb. Exact duplicates stay ambiguous.
        let clean = names.map { name in
            name.components(separatedBy: .controlCharacters).joined(separator: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let full = clean.joined(separator: " › ")
        if full.utf8.count <= 230 { return full }
        return NotesText.prefix(clean.first ?? "", bytes: 92) + " › … › " +
            NotesText.prefix(clean.last ?? "", bytes: 112)
    }

    static func actions(_ request: AppleSourceRequest) throws -> Set<String> {
        let call = request.invocation
        let actions = Set(request.actions)
        let allowed = AppleRoute.all.filter { $0.profile == "apple.notes" }.map(\.operation)
        guard call.profile == "apple.notes", call.authorization, call.operation == "selectSource",
              !call.mutation, call.resource.isEmpty, call.caller == "view",
              call.input == .object(["actions": .array(request.actions.map(ComponentJSON.string))]),
              !actions.isEmpty, actions.count == request.actions.count, actions.isSubset(of: allowed),
              actions.isDisjoint(with: ["update", "append"]) || actions.contains("get"),
              actions.isDisjoint(with: ["open", "get"]) || !actions.isDisjoint(with: ["list", "search"])
        else { throw AppleFailure.invalid }
        return actions
    }

    static func enumerate(_ ae: AutomationSession, actions: Set<String>, project: UUID?) throws -> [Self] {
        let count = try ae.count(.account)
        guard count <= 64 else { throw AppleFailure.tooLarge }
        let writes = !actions.isDisjoint(with: ["create", "append", "update"])
        var options = [Self]()
        var visited = Set<String>()

        func collect(_ parent: AEObject, account: String, ids: [String], names: [String], shared: Bool) throws {
            let count = try ae.count(.folder, of: parent)
            guard count <= 512 else { throw AppleFailure.tooLarge }
            for i in 0..<count {
                let indexed = parent.child(.folder, .index(i + 1))
                let id = try ae.get(.id, of: indexed).text()
                let folder = parent.child(.folder, .id(id))
                // Some Notes versions also enumerate descendants on an account.
                // Only follow a child through its actual containing folder.
                let container = try ae.get(.container, of: folder)
                let kind: AEKind = ids.isEmpty ? .account : .folder
                guard (try? container.selector(kind)) == .id(parent.id ?? "") else { continue }
                guard visited.insert(try NotesHandles.digest([account, id])).inserted else { continue }
                guard visited.count <= 512, ids.count < 6 else { throw AppleFailure.tooLarge }
                let isShared = try shared || ae.get(.shared, of: folder).bool()
                if isShared && writes { continue }
                let path = names + [try ae.get(.name, of: folder).text()]
                let scope = NotesScope(account: account, folders: ids + [id],
                                       labelDigest: try NotesHandles.digest(path), actions: actions, project: project)
                options.append(Self(scope: scope, names: path, shared: isShared))
                try collect(folder, account: account, ids: scope.folders, names: path, shared: isShared)
            }
        }
        for i in 0..<count {
            let id = try ae.get(.id, of: AEObject.application.child(.account, .index(i + 1))).text()
            let account = AEObject.application.child(.account, .id(id))
            let name = try ae.get(.name, of: account).text()
            try collect(account, account: id, ids: [], names: [name], shared: false)
        }
        guard !options.isEmpty else { throw AppleFailure.unavailable }
        return options
    }
}

extension NotesScope {
    var automation: AutomationNotes {
        .folder(account: account, folder: folders.last ?? "", ancestors: Array(folders.dropLast()))
    }

    var folder: AEObject {
        folders.reduce(AEObject.application.child(.account, .id(account))) { $0.child(.folder, .id($1)) }
    }

    /// Fail closed if a selector stopped resolving, changed account or parent,
    /// became shared or no longer matches the label the user approved.
    func verify(_ ae: AutomationSession) throws -> NotesSource {
        var parent = AEObject.application.child(.account, .id(account))
        guard !folders.isEmpty, try ae.get(.id, of: parent).text() == account else { throw AppleFailure.revoked }
        var names = [try ae.get(.name, of: parent).text()]
        var shared = false
        for id in folders {
            let item = parent.child(.folder, .id(id))
            guard try ae.get(.id, of: item).text() == id,
                  try ae.get(.container, of: item).selector(parent.kind ?? .account) == .id(parent.id ?? "")
            else { throw AppleFailure.revoked }
            names.append(try ae.get(.name, of: item).text())
            shared = try shared || ae.get(.shared, of: item).bool()
            parent = item
        }
        guard try NotesHandles.digest(names) == labelDigest else { throw AppleFailure.revoked }
        return NotesSource(scope: self, names: names, shared: shared)
    }
}
