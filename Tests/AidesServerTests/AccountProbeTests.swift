#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct AccountProbeTests {
    struct Peer {
        let root: URL
        let transport: ServiceTransport

        func mode(_ value: String) throws {
            try Data(value.utf8).write(to: root.appending(path:"scenario"), options:.atomic)
        }

        var events: [String] {
            let log = try? String(contentsOf:root.appending(path:"events"), encoding:.utf8)
            return log?.split(separator:"\n").map(String.init) ?? []
        }

        func wait(for condition: () -> Bool) async throws {
            for _ in 0..<400 {
                if condition() { return }
                try await Task.sleep(for:.milliseconds(10))
            }
            throw ServiceTransportError.timeout
        }
    }

    func isolated(_ run: (Peer) async throws -> Void) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        try FileManager.default.createDirectory(at:root, withIntermediateDirectories:false)
        defer { try? FileManager.default.removeItem(at:root) }
        let server = Process(), pipe = Pipe()
        let script = URL(filePath:#filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path:"Fixtures/Transport/account_probe.py")
        server.executableURL = URL(filePath:"/usr/bin/python3")
        server.arguments = ["-I",script.path]
        server.currentDirectoryURL = root
        server.standardOutput = pipe
        try server.run()
        defer { stopLoopbackServer(server) }
        let line = String(decoding:pipe.fileHandleForReading.availableData,as:UTF8.self)
        let port = try #require(Int(line.trimmingCharacters(in:.whitespacesAndNewlines)))
        let anchor = try Data(contentsOf:root.appending(path:"ca.der"))
        let peer = Peer(root:root, transport:.init(loopbackTestAnchor:anchor,port:port))
        try await run(peer)
        #expect(!peer.events.contains("invalid"))
    }

    @Test func authenticationHasNoMailboxOrEnvelopeCommands() async throws {
        try await isolated { peer in
            for mode in ["imap","imap-deny","smtp","smtp-deny","icloud","icloudsmtp"] {
                try peer.mode(mode)
                let name = mode.hasPrefix("icloud") ? "sender@icloud.com" : "me@example.test"
                let incoming = mode.hasPrefix("imap") || mode == "icloud"
                let url = switch mode {
                case "icloud": "imaps://imap.mail.me.com:993"
                case "icloudsmtp": "smtp+starttls://smtp.mail.me.com:587"
                default: incoming ? "imaps://origin.test:993" : "smtps://origin.test:465"
                }
                let target = try ServiceEndpoint(official:url)
                do {
                    try await peer.transport.mail(target) { stream in
                        if incoming {
                            try await IMAPWire.probe(stream,user:name,password:"fixture",check:{})
                        } else {
                            try await SMTPClient.probe(stream,user:name,password:"fixture",
                                                       greeting:target.scheme == "smtps",check:{})
                        }
                    }
                    #expect(!mode.hasSuffix("-deny"))
                } catch ComponentAdapterError.denied {
                    #expect(mode.hasSuffix("-deny"))
                }
            }
            try await peer.wait { peer.events.count == 12 }
            #expect(peer.events.filter { $0 == "login-only" }.count == 6)
        }
    }
}
#endif
