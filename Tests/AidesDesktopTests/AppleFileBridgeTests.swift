import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct AppleFileBridgeTests {
    @MainActor private final class Offer {
        let ticket = UUID()
        let lease = UUID()
        let expires = Date.now.addingTimeInterval(30)
        let call: AppleInvocation
        let revoke: Bool
        var response: AppleResult?
        var checks = 0

        init(_ call: AppleInvocation, revoke: Bool) {
            self.call = call
            self.revoke = revoke
        }

        func send(_ request: AppleBridgeCall) throws -> AppleBridgeReply {
            #expect(request.workspace == call.workspace)
            switch request.action {
            case .register:
                #expect(request.capabilities?.services.first?.profile == "apple.files")
                #expect(request.capabilities?.services.first?.operations.contains("browse") == true)
            case .poll: return .init(ticket: ticket)
            case .claim:
                #expect(request.ticket == ticket)
                return .init(ticket: ticket, lease: lease, invocation: call, expires: expires)
            case .check:
                #expect(request.ticket == ticket && request.lease == lease)
                checks += 1
                if revoke && checks >= 2 { throw AppleFailure.revoked }
                return .init(ticket: ticket, lease: lease, expires: expires)
            case .complete:
                #expect(request.ticket == ticket && request.lease == lease)
                response = request.result
            case .disconnect: break
            }
            return .init()
        }
    }

    @Test func pairedLeaseDeliversOnlyToTheInteractiveTargetAndVerifiesEveryAccess() async throws {
        let sample = FileDeviceSample()
        try sample.setup()
        defer { sample.cleanup() }
        let file = sample.root.appending(path: "example.txt")
        try Data("selected".utf8).write(to: file)
        var selections = 0
        let roots = AppleFileRoots(vault: sample.vault()) { request in
            #expect(request.invocation.target == sample.target)
            #expect(request.invocation.origin == sample.origin)
            selections += 1
            return .init(url: sample.root, syncFolder: false)
        }
        roots.start(workspace: sample.workspace, device: sample.target, protected: { [] })
        let adapter = AppleFilesAdapter(roots: roots, presentation: nil)
        func deliver(_ call: AppleInvocation, session: AppleSession = .interactive,
                     revoke: Bool = false) async throws -> AppleResult {
            let registry = AppleServiceRegistry([adapter], session: { session })
            let offer = Offer(call, revoke: revoke)
            let bridge = AppleDesktopBridge(workspace: sample.workspace, device: sample.target,
                                            registry: registry, connected: { true }, send: { try offer.send($0) })
            defer { bridge.stop() }
            #expect(try await bridge.poll())
            for _ in 0..<250 where offer.response == nil {
                try await Task.sleep(for: .milliseconds(20))
            }
            if offer.response?.value != nil { #expect(offer.checks >= 3) }
            return try #require(offer.response)
        }
        let actions = ComponentJSON.object(["actions": .array([.string("browse")])])
        let forged = try await deliver(sample.call("selectSource", input: actions, target: sample.origin))
        #expect(forged.failure == .unauthorized)
        let locked = try await deliver(sample.call("selectSource", input: actions), session: .locked)
        #expect(locked.failure == .locked)
        #expect(selections == 0)
        let authorization = try await deliver(sample.call("selectSource", input: actions))
        #expect(selections == 1)
        let resource = try #require(authorization.value?["resourceID"]?.stringValue)
        let encoded = try JSONEncoder().encode(authorization)
        #expect(!String(decoding: encoded, as: UTF8.self).contains(sample.root.path))
        let input = ComponentJSON.object(["folder": .string(""), "query": .string(""),
                                          "limit": .number(10), "offset": .number(0)])
        let listing = try await deliver(sample.call("browse", resource, input: input))
        #expect(listing.value?["items"]?.arrayValue?.first?["name"] == .string("example.txt"))
        let revoked = try await deliver(sample.call("browse", resource, input: input), revoke: true)
        #expect(revoked.failure == .revoked && revoked.value == nil)
        #expect(selections == 1)
    }
}
