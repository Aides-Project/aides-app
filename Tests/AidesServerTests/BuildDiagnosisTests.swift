#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

/// Supply clean development archives and their CLI-produced checksum files.
/// The synthetic account is accepted only by the loopback test transport.
private let archives = ProcessInfo.processInfo.environment["AIDES_DIAGNOSIS_ARCHIVES"]

private extension VercelFixture {
    func installPackages(_ names: [String], grant: UUID) async throws -> [String: UUID] {
        let directory = URL(filePath: try #require(archives))
        try LocalImport.makeDirectory(registry.data)
        return try await service.store.update { state in
            state.app.devices += [owner, remote]
            var profile = DeviceProfile(owner.id, alias: "Selected host", enabled: true)
            profile.verifiedHost = true
            profile.systemGrant = grant
            state.devices = DeviceBoard()
            state.devices?.host = owner.id
            state.devices?.profiles = [profile, DeviceProfile(remote.id, alias: "Peer", enabled: false)]
            state.app.areas.append(area)
            state.contextRevision = state.contextRevision ?? 0
            var ids = [String: UUID]()
            for key in names {
                let file = directory.appending(path: key + "-1.0.0.zip")
                let bytes = try Data(contentsOf: file)
                let sum = try String(contentsOf: file.appendingPathExtension("sha256"), encoding: .utf8)
                try #require(sum.split(separator: " ").first.map(String.init) == LocalImport.digest(bytes))
                try registry.install(ComponentArchive.unpack(bytes), state: &state)
                let package = try #require(state.installed?.values.first { $0.manifest.id == key })
                ids[key] = package.installation
            }
            state.components.areaMembers = [area.id: ids.values.map(\.uuidString)]
            state.revise()
            return ids
        }
    }

    func page(_ installation: UUID, connector: String, view: String, resource: String,
              operations: [String], selection: [String: CJ] = [:]) async throws -> ComponentBinding {
        try await service.store.update { state in
            var fields = selection
            fields["installation"] = .id(installation)
            fields["area"] = .id(area.id)
            fields["kind"] = .string("connector")
            fields["entry"] = .string(connector)
            fields["operations"] = .array(operations.map(CJ.string))
            fields["resources"] = .array([.string(resource)])
            try state.saveBinding(.object(fields), registry: registry)
            let source = try #require(state.bindings?.last)
            try state.saveBinding(.object(["installation": .id(installation), "area": .id(area.id),
                "kind": .string("view"), "entry": .string(view), "connector": .id(source.id)]), registry: registry)
            return try #require(state.bindings?.last)
        }
    }

    func discover(_ page: ComponentBinding, operations: Set<String>) async throws {
        let state = await service.store.snapshot()
        let source = try state.pageConnector(page)
        let draft = OptionsRequest(Chat(title: "Build failure", role: .area, areaID: area.id))
        let options = try OperationGateway(registry: registry).options(draft, device: owner.id, in: state, target: source.id)
        let actions = Set(options.operations.map(\.id))
        try #require(operations.isSubset(of: actions))
        #expect(options.operations.allSatisfy { $0.binding.id == source.id })
    }

    func request(_ page: ComponentBinding, _ operation: String, _ input: [String: CJ] = [:],
                 automatic: Bool = false, sender: UUID? = nil,
                 delivery: ComponentDelivery = .init()) async throws -> CJ {
        let reply = try await service.invokePage(.object([
            "action": .string("invoke"), "hostCapabilities": HostCapability.advertisement,
            "binding": .id(page.id), "version": .int(page.version), "area": .id(page.area),
            "operation": .string(operation), "requestID": .id(UUID()), "presentationVersion": .int(4),
            "readOnly": .bool(automatic), "input": .object(input)
        ]), device: sender ?? owner.id, delivery: delivery)
        return reply
    }

    func decide(_ page: ComponentBinding, approval: UUID, allow: Bool, sender: UUID,
                delivery: ComponentDelivery = .init()) async throws -> CJ {
        try await service.invokePage(.object([
            "action": .string("approve"), "hostCapabilities": HostCapability.advertisement,
            "binding": .id(page.id), "version": .int(page.version), "area": .id(page.area),
            "approval": .id(approval), "presentationVersion": .int(4), "allow": .bool(allow)
        ]), device: sender, delivery: delivery)
    }

    func reviewedRead(_ page: ComponentBinding, operation: String, input: [String: CJ]) async throws -> CJ {
        let before = try calls()
        let pending = try await request(page, operation, input, sender: remote.id, delivery: delivery)
        try #require(pending["status"] == .string("waiting"))
        let id = try #require(pending["approval"]?.uuid)
        await #expect(throws: (any Error).self) {
            try await decide(page, approval: id, allow: true, sender: owner.id, delivery: delivery)
        }
        try #require(try calls() == before)
        let result = try await decide(page, approval: id, allow: true, sender: remote.id, delivery: delivery)
        #expect(!String(decoding: try JSONEncoder().encode(result), as: UTF8.self).contains("never-raw"))
        return try #require(result["data"])
    }

    func correlate(_ repo: Repository, git: UUID, vercel: UUID) async throws -> [String: String] {
        try repo.write("dependencies.txt", "parser\ncompiler\n")
        try repo.git("add", "dependencies.txt")
        try repo.git("commit", "-m", "Install compiler")
        let base = try repo.git("rev-parse", "HEAD")
        try repo.write("dependencies.txt", "parser\n")
        try repo.git("commit", "-am", "Remove compiler")
        let head = try repo.git("rev-parse", "HEAD")
        try head.write(to: root.appending(path: "revision"), atomically: true, encoding: .utf8)
        let marker = repo.root.appending(path: "unexpected")
        let hook = ".git/hooks/post-index-change"
        try repo.write(hook, "#!/bin/sh\ntouch '\(marker.path)'\n")
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: repo.folder.appending(path: hook).path)
        try repo.git("config", "core.fsmonitor", repo.folder.appending(path: hook).path)
        let index = repo.folder.appending(path: ".git/index")
        let original = try Data(contentsOf: index)
        let token = UUID()
        try JSONEncoder().encode(["path": repo.folder.path]).write(to: registry.data.appending(path: token.uuidString + ".directory"))
        let page = try await page(git, connector: "git", view: "repository", resource: "repository",
                                  operations: ["status", "history", "diff"], selection: ["directoryToken": .id(token)])
        try await discover(page, operations: ["status", "history", "diff"])
        let status = try await request(page, "status", automatic: true)
        try #require(status["data"]?["head"] == .string(head))
        #expect(status["data"]?["reason"] == .string("policy"))
        let scope: [String: CJ] = ["path": .string("dependencies.txt"), "from": .string(base), "to": .string(head)]
        let history = try await request(page, "history", scope)
        #expect(history["data"]?["items"]?.list.first?["subject"] == .string("Remove compiler"))
        let diff = try await request(page, "diff", scope)
        try #require(diff["data"]?["text"]?.text.contains("-compiler") == true)
        await #expect(throws: (any Error).self) {
            try await request(page, "status", ["command": .string("touch '\(marker.path)'")], automatic: true)
        }
        await #expect(throws: (any Error).self) {
            try await request(page, "stage", ["paths": .array([.string("dependencies.txt")])])
        }
        #expect(!FileManager.default.fileExists(atPath: marker.path))
        #expect(try Data(contentsOf: index) == original)
        #expect(try repo.git("rev-parse", "HEAD") == head)

        let service = try await bind(vercel, subject: "team_alpha", secret: "fixture", entry: "vercel")
        try await discover(service.page, operations: ["deployments", "events"])
        await #expect(throws: (any Error).self) { try await request(service.page, "deploy", sender: remote.id, delivery: delivery) }
        #expect(try calls().isEmpty)
        let week = try await reviewedRead(service.page, operation: "deployments", input: ["days": .string("7"),
            "environment": .string("production"), "state": .string("ERROR")])
        let failed = try #require(week["items"]?.list.first)
        try #require(failed["repository"] == .string("demo/sample") && failed["commit"] == .string(head))
        try #require(failed["state"] == .string("ERROR") && failed["environment"] == .string("production"))
        let deployment = try #require(failed["id"]?.stringValue)
        let events = try await reviewedRead(service.page, operation: "events", input: ["id": .string(deployment)])
        let category = try #require(events["items"]?.list.first?["category"]?.stringValue)
        try #require(category == "missing dependency")
        #expect(try calls() == ["GET /v9/projects/prj_Example", "GET /v7/deployments",
            "GET /v9/projects/prj_Example", "GET /v7/deployments", "GET /v3/deployments/dpl_Error/events"])
        try await checkSafety()
        return ["repository": "demo/sample", "revision": head, "deployment": deployment, "diagnosis": category]
    }
}

struct BuildDiagnosisTests {
    @Test(.enabled(if: archives != nil))
    func correlateFailureWithExactRepositoryRevision() async throws {
        try await VercelTests().fixture { f in
            let repo = try Repository()
            defer { repo.remove() }
            let ids = try await f.installPackages(["git", "vercel"], grant: UUID())
            let result = try await f.correlate(repo, git: #require(ids["git"]), vercel: #require(ids["vercel"]))
            #expect(result["deployment"] == "dpl_Error")
        }
    }
}
#endif
