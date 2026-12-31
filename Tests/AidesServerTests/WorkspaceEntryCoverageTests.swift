import AidesCore
import Foundation
import Testing
import Vapor
@testable import AidesServer

/// Test inventory only. Neither the dispatcher nor the authorization policy
/// consults this file. Each row names an EQ scenario and its negative boundary.
struct WorkspaceEntryCoverageTests {
    private let root = URL(filePath: #filePath).deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()

    private func source(_ path: String) throws -> String {
        try String(contentsOf: root.appending(path: "Sources/" + path + ".swift"), encoding: .utf8)
    }

    private struct Inventory {
        var routes = Set<String>()
        var publicRoutes = Set<String>()
        var branches = [String: Set<String>]()
    }

    private func inventory() throws -> Inventory {
        let file = root.appending(path: "Tests/Fixtures/Parity/operations.txt")
        let lines = try String(contentsOf: file, encoding: .utf8).split(separator: "\n")
        var table = Inventory()
        var cases = Set<String>()
        for line in lines.dropFirst() {
            let fields = line.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
            try #require(fields.count == 12 && fields.allSatisfy { !$0.isEmpty }, "Incomplete row: \(line)")
            cases.insert(fields[0])
            let endpoint = fields[1].split(separator: " ", maxSplits: 1)
            try #require(endpoint.count == 2)
            if endpoint[0] != "LOCAL" {
                for path in endpoint[1].split(separator: ",") {
                    let key = endpoint[0] + " " + (path.hasPrefix("/") ? "" : "/api/v1/") + path
                    table.routes.insert(String(key))
                    if fields[6] == "public" { table.publicRoutes.insert(String(key)) }
                }
            }
            if fields[2] != "route" {
                for action in fields[3].split(separator: " ") {
                    let added = table.branches[fields[2], default: []].insert(String(action)).inserted
                    #expect(added, "Ambiguous operation: \(line)")
                }
            }
            let test = root.appending(path: "Tests/AidesServerTests/" + fields[11] + ".swift")
            #expect(FileManager.default.fileExists(atPath: test.path), "Missing regression: \(line)")
        }
        #expect(cases == Set((1...11).map { String(format: "EQ%02d", $0) }))
        #expect(table.publicRoutes == ["GET /api/v1/health", "POST /api/v1/pair", "GET /auth/callback"])
        return table
    }

    @Test func classifiedRoutesDenyInvalidCredentialsBeforeDispatch() async throws {
        var table = try inventory()
        if ProcessInfo.processInfo.environment["AIDES_DISABLE_SYNC"] == "1" {
            table.routes.subtract(["GET /api/v1/sync/bootstrap", "GET /api/v1/sync/changes",
                                   "GET /api/v1/tasks/:id/progress"])
        }
        try await WorkspaceSessionTests.isolated { app, _ in
            let registered = app.routes.all
            #expect(Set(registered.map(\.description)) == table.routes)
            #expect(registered.count == table.routes.count)
            for route in registered where !table.publicRoutes.contains(route.description) {
                let path = "/" + route.path.map { component in
                    let part = String(describing: component)
                    return part.hasPrefix(":") ? UUID().uuidString : part
                }.joined(separator: "/")
                let result = try await WorkspaceSessionTests.send(app, route.method, path, token: Host.token())
                #expect(result.status == .unauthorized, "Authentication missing: \(route.description)")
            }
        }
    }

    @Test func everyComponentActionRejectsARevokedCallerBeforeDispatch() async throws {
        let operations = try #require(inventory().branches["manage"])
        try await WorkspaceSessionTests.isolated { app, service in
            let peer = try await service.pair(code: service.host.createInvite(), name: "Same name")
            let other = try await service.pair(code: service.host.createInvite(), name: "Same name")
            _ = try await service.revoke(peer.deviceID, deviceID: other.deviceID)
            let before = await service.store.snapshot()
            for action in operations {
                let body = try AppJSON.encoder().encode(["action": action, "device": other.deviceID.uuidString])
                let result = try await WorkspaceSessionTests.send(app, .POST, "/api/v1/components/manage",
                                                               token: peer.token, body: body)
                #expect(result.status == .unauthorized, "Revoked caller was not rejected for \(action)")
            }
            let after = await service.store.snapshot()
            #expect(before.app.revision == after.app.revision)
            #expect(before.contextRevision == after.contextRevision)
        }
    }

    // Multiplexed routes have no independent Vapor paths. Compare the actual
    // action selectors, including the dataset fallback and non-switch branches.
    private func actions(_ code: String) -> Set<String> {
        var names = Set<String>()
        for item in code.matches(of: /\bcase\s+("[^":]+"(?:\s*,\s*"[^":]+")*)\s*:/) {
            for value in item.1.matches(of: /"([^"]+)"/) { names.insert(String(value.1)) }
        }
        for item in code.matches(of: /\baction\s*==\s*"([^"]+)"/) { names.insert(String(item.1)) }
        for item in code.matches(of: /\[("[^"\]]+"(?:\s*,\s*"[^"\]]+")*)\]\.contains\(action\)/) {
            for value in item.1.matches(of: /"([^"]+)"/) { names.insert(String(value.1)) }
        }
        for item in code.matches(of: /\["action"\]\s*==\s*\.string\("([^"]+)"\)/) {
            names.insert(String(item.1))
        }
        return names
    }

    private func enumCases(_ name: String, in file: String) throws -> Set<String> {
        let text = try source(file)
        let declaration = try #require(text.range(of: "enum " + name + ":"))
        let body = try #require(text[declaration.upperBound...].split(separator: "}", maxSplits: 1).first)
        var result = Set<String>()
        for item in body.matches(of: /\bcase\s+([a-zA-Z_][^\n}]*)/) {
            let names = item.1.replacing(/\([^)]*\)/, with: "")
            for part in names.split(separator: ",") {
                let name = try #require(part.firstMatch(of: /[a-zA-Z_][a-zA-Z0-9_]*/))
                result.insert(String(name.0))
            }
        }
        return result
    }

    @Test func allMultiplexedOperationsHaveParityCases() throws {
        let table = try inventory().branches
        var found = [String: Set<String>]()
        let routes = try source("AidesServer/Components/ComponentRoutes")
        let start = try #require(routes.range(of: "func manage("))
        let end = try #require(routes.range(of: "func replaceOfficial("))
        let admin = try source("AidesServer/Components/ComponentAdministration")
        let dataset = try #require(admin.range(of: "func editDataset("))
        found["manage"] = actions(String(routes[start.lowerBound..<end.lowerBound]))
            .union(actions(String(admin[dataset.lowerBound...])))
        found["resource"] = actions(try source("AidesServer/Operations/ResourceRoutes"))
        found["approval"] = Set(ApprovalMode.allCases.map(\.rawValue))
        found["projectEdit"] = Set(ProjectEditKind.allCases.map(\.rawValue))
        found["project"] = Set(ProjectAction.allCases.map(\.rawValue))
        found["location"] = Set(FileLocationAction.allCases.map(\.rawValue))
        found["file"] = Set(FileAction.allCases.map(\.rawValue))
        found["appleProfile"] = Set(AppleRoute.all.map(\.profile))
        found["host"] = Set(try source("AidesServer/Components/Host/HostContract")
            .matches(of: /\(\.(\w+),\s*"(\w+)"\)/).map { String($0.1) + "." + String($0.2) })
        for (group, file) in ["device": "DeviceFiles", "apple": "AppleBridge", "access": "DeviceFolderEdit",
                              "reviewer": "OperationReviewer", "canvas": "CanvasRevision"] {
            found[group] = try enumCases("Action", in: "AidesCore/" + file)
        }
        found["lookup"] = try enumCases("Operation", in: "AidesServer/Context/Lookup")
        found["memory"] = try enumCases("MemoryChange", in: "AidesCore/ContextSettings")
        found["copy"] = try enumCases("FileCopyRequest", in: "AidesCore/FileCopy")
        found["legacy"] = try enumCases("ComponentChange", in: "AidesCore/Components")
        found["handoff"] = try enumCases("AreaHandoffAction", in: "AidesServer/Operations/AreaHandoffIntent")
        let entry = try source("AidesServer/Entry")
        found["command"] = Set(entry.matches(of: /(?:case |command == )"([\w-]+)"/).map { String($0.1) })
            .subtracting(["--version", "mlx-smoke", "benchmark-operation-review"])
        let service = try source("AidesServer/AidesService")
        let background = try #require(service.range(of: "func start() async"))
        let stop = try #require(service.range(of: "func authenticatedDevice("))
        found["background"] = Set(service[background.lowerBound..<stop.lowerBound]
            .matches(of: /await (\w+)\(/).map { String($0.1) })
        for group in Set(table.keys).union(found.keys).subtracting(["ui", "link"]) {
            #expect(found[group] == table[group], "Review initiator, target, delivery and parity tests for \(group)")
        }
    }

    @Test func desktopLocalBranchesAndDeepLinksAreAccountedFor() throws {
        let table = try inventory().branches
        let desktop = root.appending(path: "Sources/AidesDesktop")
        let files = try #require(FileManager.default.enumerator(at: desktop, includingPropertiesForKeys: nil))
        var local = Set<String>()
        var links = [String]()
        for case let file as URL in files where file.pathExtension == "swift" {
            let text = try String(contentsOf: file, encoding: .utf8)
            if text.contains("isLocalMode") || text.contains("isLoopback") || text.contains(".mode.isLocal") {
                local.insert(file.deletingPathExtension().lastPathComponent)
            }
            for item in text.matches(of: /\.onOpenURL\s*\{/) {
                let handler = text[item.range.upperBound...].prefix(300)
                links.append(try #require(handler.firstMatch(of: /(\w+)\.link\(/)).1.description)
            }
        }
        // Removing a local condition is fine. A new local-only UI must explain
        // the corresponding business path for a peer.
        #expect(local.subtracting(table["ui"] ?? []).isEmpty)
        #expect(links.sorted() == (table["link"] ?? []).sorted())
    }
}
