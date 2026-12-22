#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct MailComposeServiceTests {
    @Test func reserveAppendAndReopen() async throws {
        try await IMAPTests().loopback { peer in
            let client = try await MailPeer(peer.client(scopes:["mail.list","mail.body","mail.draft"]).session)
            let items = try await client.call("inbox",["unread":.bool(true)])
            let row = try #require(items["items"]?.list.first)
            let template = try await client.call("compose",["id":try #require(row["id"]),
                "version":try #require(row["version"]),"mode":.string("replyAll"),"from":.string("me@example.test")])
            #expect(template["to"] == .string("mail@test.invalid"))
            var fields = try #require(template.objectValue)
            fields["status"] = nil
            fields["bcc"] = .string("blind@example.test")
            fields["body"] = .string("正文\nreply")
            let message = fields
            try peer.mode("drop")
            let id = UUID()
            let draft = try await client.call("draft",message,id:id)
            #expect(draft["status"] == .string("verified"))
            let selected:[String:CJ] = ["id":try #require(draft["id"]),"version":try #require(draft["version"])]
            let opened = try await client.call("reopen",selected)
            for key in MailCompose.keys where key != "source" { #expect(opened[key] == message[key]) }
            #expect(opened["source"] != .string(""))
            await #expect(throws:ComponentAdapterError.conflict) { try await client.call("draft",message,id:id) }
            #expect(peer.calls.filter { $0 == "APPEND" }.count == 1)
            let url = peer.root.appending(path:"draft")
            var data = try Data(contentsOf:url)
            data[data.count - 4] = 88
            try data.write(to:url)
            await #expect(throws:ComponentAdapterError.conflict) { try await client.call("reopen",selected) }
            let local = message.merging(["local":CJ.string(""),"revision":.string("")]) { $1 }
            let calls = peer.calls.count
            let saved = try await client.call("localdraft",local)
            let reopened = try await client.call("localopen",["local":try #require(saved["local"]),
                "revision":try #require(saved["revision"])])
            #expect(reopened["body"] == message["body"])
            #expect(peer.calls.count == calls)
        }
    }

    func smtpLoopback(_ work:(URL,ServiceTransport) async throws -> Void) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:false)
        defer { try? FileManager.default.removeItem(at:root) }
        let server = Process(), pipe = Pipe()
        let script = URL(filePath:#filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path:"Fixtures/Transport/smtp.py")
        server.executableURL = URL(filePath:"/usr/bin/python3")
        server.arguments = ["-I",script.path]
        server.currentDirectoryURL = root
        server.standardOutput = pipe
        try server.run()
        defer { stopLoopbackServer(server) }
        let line = String(decoding:pipe.fileHandleForReading.availableData,as:UTF8.self)
        let port = try #require(Int(line.trimmingCharacters(in:.whitespacesAndNewlines)))
        let anchor = try Data(contentsOf:root.appending(path:"ca.der"))
        let transport = ServiceTransport(loopbackTestAnchor:anchor,port:port)
        try await work(root,transport)
    }

    @Test func stageReviewDispatchAndRestart() async throws {
        try await smtpLoopback { root,transport in
            try await stageAndRestart(root,transport:transport)
        }
    }

    private func stageAndRestart(_ root:URL,transport:ServiceTransport) async throws {
        let fixture = SMTPClientTests()
        for scenario in ["ok-service","drop-service","upgrade-service"] {
            try Data(scenario.utf8).write(to:root.appending(path:"scenario"))
            let host = try Host(environment:["AIDES_DATA_DIR":root.appending(path:scenario).path])
            let service = try await AidesService(host:host)
            let cloud = scenario == "upgrade-service"
            let binding = try await fixture.setup(service,host:host,cloud:cloud,mismatch:false)
            let peer = try await MailPeer(fixture.prepare(service,host:host,binding:binding,
                transport:transport,id:UUID(),input:.object([:])))
            let login = try await peer.call("identities")
            let identity = try #require(login["items"]?.list.first)
            let sender = try #require(identity["from"])
            let fields = try #require(SMTPMessageTests.input(["from":sender]).objectValue)
            let staged = try await peer.call("draft",fields)
            let letter = fields.merging(["id":try #require(staged["id"]),"version":try #require(staged["version"]),
                                         "identity":try #require(identity["identity"])]) { $1 }
            let review = try await MailComposeService.review(peer.request("send",letter))
            #expect(review?.contains("blind@example.test") == true)
            await #expect(throws:ComponentAdapterError.conflict) {
                try await peer.call("send",letter.merging(["body":CJ.string("changed")]) { $1 })
            }
            await #expect(throws:ComponentAdapterError.denied) { try await peer.call("send",letter,caller:"agent") }
            let operation = UUID(), unknown = scenario == "drop-service"
            if unknown {
                await #expect(throws:ComponentAdapterError.unknown) { try await peer.call("send",letter,id:operation) }
            } else {
                let result = try await peer.call("send",letter,id:operation)
                #expect(result["status"] == .string("accepted") && result["code"] == .int(250))
            }
            let second = try await AidesService(host:host)
            let restarted = try await MailPeer(fixture.prepare(second,host:host,binding:binding,
                transport:transport,id:UUID(),input:.object([:])))
            let receipt = try await restarted.call("reconcile",["operation":.id(operation)])
            #expect(receipt["status"] == .string(unknown ? "unknown":"accepted"))
            #expect(receipt["filed"] == .bool(false))
            #expect(receipt["recipients"] == .array([.int(250),.int(550),.int(251)]))
            await #expect(throws:ComponentAdapterError.conflict) { try await restarted.call("send",letter) }
        }
        let events = try String(contentsOf:root.appending(path:"events"),encoding:.utf8).split(separator:"\n")
        #expect(!events.contains("invalid"))
        #expect(events.filter { $0 == "data" }.count == 3)
    }
}
#endif
