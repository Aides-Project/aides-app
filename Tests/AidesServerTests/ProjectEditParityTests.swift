import AidesCore
import Foundation
import Testing
import Vapor
@testable import AidesServer

private extension OperationFixture {
    func selectEdit(_ id: UUID, _ url: URL, device: UUID? = nil, pinned: ComponentFilePin? = nil,
                    issued: Date = .now) async throws -> CJ {
        let root = ComponentRegistry(workspace: service.host.directory).data
        try LocalImport.makeDirectory(root)
        let ticket = UUID()
        let file = root.appending(path: ticket.uuidString + ".directory")
        let pin = try pinned ?? ComponentFilePin.choose(url, directory: url == folder)
        var fields = ["path": url.path, "request": id.uuidString, "parent": pin.identity,
                      "issued": String(issued.timeIntervalSince1970)]
        fields["version"] = pin.version
        try JSONEncoder().encode(fields).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        return try await chooseResource(["op": .string("select"), "id": .id(id), "ticket": .id(ticket)],
                                        device: device ?? owner)
    }
}

struct ProjectEditParityTests {
    private func setup(_ f: OperationFixture) async throws -> (UUID, UUID, [String:CJ]) {
        try await f.registerResourceHost()
        let third = try await f.service.pair(code: f.service.host.createInvite(), name: "Peer").deviceID
        let (_, state, run) = try await f.editContext()
        try await f.service.store.update { live in
            live.runs = state.runs
            live.app.chats = state.app.chats
        }
        let grant = try #require(state.checkFolders?[f.project.id])
        return (run, third, [
            "op": .string("start"), "purpose": .string("projectEdit"), "target": .id(f.owner),
            "area": .id(grant.area), "project": .id(f.project.id), "binding": .id(grant.binding.id),
            "run": .id(run), "folder": .bool(false)
        ])
    }

    @Test(arguments: [0, 1, 2])
    func requesterSelectorApproverAndUndoRemainIndependent(_ index: Int) async throws {
        let f = try await OperationFixture(reports: false)
        defer { f.cleanup() }
        let (run, third, request) = try await setup(f)
        let actors = [f.owner, f.peer, third]
        let requester = actors[index], approver = actors[(index + 1) % 3], reviewer = actors[(index + 2) % 3]
        let items: [ProjectEditInput] = [
            .init(kind: .modify, name: "one.txt", text: "after"),
            .init(kind: .move, name: "two.txt", destination: "renamed.txt"),
            .init(kind: .delete, name: "three.txt"),
            .init(kind: .create, name: "four.txt", text: "new"),
            .init(kind: .create, name: "five.txt", text: "new")
        ]
        let original = Data("before".utf8)
        var tickets = [UUID]()
        for item in items.dropLast() {
            let create = item.kind == .create
            let target = create ? f.folder : f.folder.appending(path: item.name)
            if !create { try original.write(to: target) }
            var fields = request
            fields["folder"] = .bool(create)
            let pending = try await f.chooseResource(fields, device: requester)
            let id = try pending.identifier("id")
            let ready = try await f.selectEdit(id, target)
            #expect(ready["status"] == .string("ready"))
            #expect(!String(decoding: try JSONEncoder().encode(ready), as: UTF8.self).contains(f.root.path))
            fields["op"] = .string("available")
            #expect(try await f.chooseResource(fields, device: requester)["items"]?.list.contains {
                $0["reuse"]?.uuid == id
            } == true)
            #expect(try await f.chooseResource(fields, device: reviewer)["items"]?.list.isEmpty == true)
            tickets.append(id)
        }
        tickets.append(try #require(tickets.last))
        let submission = try ProjectEditSubmission(binding: #require(request["binding"]?.uuid), target: f.owner,
                                                    items: items, tickets: tickets)
        await #expect(throws: (any Error).self) {
            try await f.service.store.submitProjectEdits(run, submission: submission, device: reviewer)
        }
        let plan = try await f.service.store.submitProjectEdits(run, submission: submission, device: requester)
        #expect(plan.device == f.owner)
        #expect(plan.items.map(\.status) == Array(repeating: .pending, count: 5))
        #expect(try await f.service.projectEditHistory(run, device: reviewer).plans == [plan])
        #expect(try Data(contentsOf: f.folder.appending(path: "one.txt")) == original)
        await #expect(throws: (any Error).self) {
            try await f.service.store.submitProjectEdits(run, submission: submission, device: requester)
        }
        let decision = ProjectEditDecision(id: plan.id, fingerprint: plan.fingerprint, sequence: 1,
                                           selected: items.map(\.id))
        let receipt = try await f.service.decideProjectEdits(run, decision: decision, device: approver)
        #expect(receipt.items.allSatisfy { $0.status == .verified })
        #expect(try Data(contentsOf: f.folder.appending(path: "one.txt")) == Data("after".utf8))
        #expect(try Data(contentsOf: f.folder.appending(path: "renamed.txt")) == original)
        #expect(!FileManager.default.fileExists(atPath: f.folder.appending(path: "three.txt").path))
        let workspace = try #require(await f.service.store.snapshot().workspaceID)
        try ProjectEditJournal.access(directory: f.service.host.directory, workspace: workspace, create: false) { journal in
            let saved = try #require(try journal.history(run).first)
            #expect(saved.requester == requester)
            #expect(saved.plan.device == f.owner)
            #expect(saved.approver == approver)
        }
        let undo = try await f.service.undoProjectEdits(run, operation: plan.id, device: reviewer)
        let restored = try await f.service.decideProjectEdits(run, decision: .init(
            id: undo.id, fingerprint: undo.fingerprint, sequence: 1, selected: undo.items.map(\.id)
        ), device: requester)
        #expect(restored.items.allSatisfy { $0.status == .verified })
        for item in items.prefix(3) { #expect(try Data(contentsOf: f.folder.appending(path: item.name)) == original) }
        for item in items.suffix(2) { #expect(!FileManager.default.fileExists(atPath: f.folder.appending(path: item.name).path)) }
    }

    @Test(arguments: ["expire", "replace", "revoke", "binding", "otherTarget", "approval", "cancel", "root"])
    func staleSelectionsCannotReadOrWrite(_ scenario: String) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let (run, third, fields) = try await setup(f)
        let path = f.folder.appending(path: "test.txt")
        let bytes = Data("before".utf8)
        try bytes.write(to: path)
        let binding = try #require(fields["binding"]?.uuid)
        for invalid: [String:CJ] in [["project": .id(UUID())], ["run": .id(UUID())], ["target": .id(third)],
                                    ["reuse": .id(binding)], ["path": .string(path.path)], ["area": .id(UUID())]] {
            await #expect(throws: (any Error).self) {
                try await f.chooseResource(fields.merging(invalid) { _, value in value })
            }
        }
        let ticket = try await f.chooseResource(fields).identifier("id")
        await #expect(throws: (any Error).self) { try await f.selectEdit(ticket, path, device: third) }
        await #expect(throws: (any Error).self) { try await f.selectEdit(ticket, f.folder.appending(path: "check.sh")) }
        let outside = f.root.appending(path: "test.txt")
        try bytes.write(to: outside)
        await #expect(throws: (any Error).self) { try await f.selectEdit(ticket, outside) }
        let pinned = try ComponentFilePin.choose(path, directory: false)
        try bytes.write(to: path, options: .atomic)
        await #expect(throws: (any Error).self) { try await f.selectEdit(ticket, path, pinned: pinned) }
        await #expect(throws: (any Error).self) {
            try await f.selectEdit(ticket, path, issued: .now.addingTimeInterval(-121))
        }
        _ = try await f.selectEdit(ticket, path)
        let item = ProjectEditInput(kind: .modify, name: "test.txt", text: "after")
        func submission(_ item: ProjectEditInput) throws -> ProjectEditSubmission {
            try ProjectEditSubmission(binding: binding, target: f.owner, items: [item], tickets: [ticket])
        }
        for bad: ProjectEditInput in [.init(kind: .delete, name: "other.txt"), .init(kind: .create, name: "new.txt", text: "")] {
            await #expect(throws: (any Error).self) {
                try await f.service.store.submitProjectEdits(run, submission: submission(bad), device: f.peer)
            }
        }
        switch scenario {
        case "expire": try await f.service.store.update { $0.context.resourceChoices[ticket]?.expires = .now }
        case "replace": try bytes.write(to: path, options: .atomic)
        case "revoke": _ = try await f.service.revoke(f.peer, deviceID: f.owner)
        case "binding": _ = try await f.service.setFolder(f.project.id, change: .init(remove: binding), device: third)
        case "otherTarget": try await f.service.store.update { $0.devices?.host = third }
        case "approval": _ = try await f.service.setApproval(f.chat.id, change: .init(mode: .ask, previous: nil, confirmed: true), device: third)
        case "cancel": _ = try await f.chooseResource(["op": .string("cancel"), "id": .id(ticket)])
        default: try Data("false".utf8).write(to: f.folder.appending(path: "check.sh"), options: .atomic)
        }
        await #expect(throws: (any Error).self) {
            try await f.service.store.submitProjectEdits(run, submission: submission(item), device: f.peer)
        }
        #expect(try await f.service.projectEditHistory(run, device: f.owner).plans.isEmpty)
        #expect(try Data(contentsOf: path) == bytes)
    }
}


extension ProjectEditParityTests {
    @Test func negotiatedProposalRouteRejectsRawAndStolenInputs() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let (run, _, fields) = try await setup(f)
        let peer = try await f.service.pair(code: f.service.host.createInvite(), name: "Peer")
        let other = try await f.service.pair(code: f.service.host.createInvite(), name: "Peer")
        let id = try await f.chooseResource(fields, device: peer.deviceID).identifier("id")
        let path = f.folder.appending(path: "one.txt")
        try Data("before".utf8).write(to: path)
        _ = try await f.selectEdit(id, path)
        let input = try ProjectEditSubmission(binding: #require(fields["binding"]?.uuid), target: f.owner,
            items: [.init(kind: .modify, name: "one.txt", text: String(repeating: "x", count: 4096))], tickets: [id])
        let data = try JSONEncoder().encode(input)
        let app = try await Application.make(.testing)
        do {
            configureRoutes(app, service: f.service)
            func submit(_ token: String, _ body: Data, negotiated: Bool = true) async throws -> Response {
                var headers = HTTPHeaders()
                headers.bearerAuthorization = .init(token: token)
                if negotiated { headers.add(name: ChatPresentationProtocol.header, value: ChatPresentationProtocol.version) }
                let uri = URI(string: "/api/v1/tasks/\(run.uuidString)/edits/proposal")
                let req = Request(application: app, method: .POST, url: uri, headers: headers,
                                  collectedBody: ByteBuffer(bytes: body), on: app.eventLoopGroup.next())
                return try await app.responder.current.respond(to: req).get()
            }
            let raw = Data("{\"path\":\"/other\",".utf8) + data.dropFirst()
            let duplicate = Data("{\"tickets\":[],".utf8) + data.dropFirst()
            #expect(try await submit(peer.token, data, negotiated: false).status == .forbidden)
            #expect(try await submit(other.token, data).status == .forbidden)
            #expect(try await submit(peer.token, raw).status == .badRequest)
            #expect(try await submit(peer.token, duplicate).status == .badRequest)
            let response = try await submit(peer.token, data)
            try #require(response.status == .ok)
            #expect(response.headers.first(name: .cacheControl) == "no-store")
            let bytes = try #require(response.body.data)
            let decoded = try AppJSON.decoder().decode(ProjectEditPlan.self, from: bytes)
            #expect(decoded.device == f.owner)
            #expect(decoded.items.first?.before == "before" && decoded.items.first?.after == input.items.first?.text)
            #expect(!String(decoding: bytes, as: UTF8.self).contains(id.uuidString))
            #expect(!String(decoding: bytes, as: UTF8.self).contains(f.folder.path))
            #expect(try await submit(peer.token, data).status == .conflict)
            #expect(try Data(contentsOf: path) == Data("before".utf8))
        } catch {
            try? await app.asyncShutdown()
            throw error
        }
        try await app.asyncShutdown()
    }
}
