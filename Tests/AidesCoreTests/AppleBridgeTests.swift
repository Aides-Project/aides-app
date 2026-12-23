import Foundation
import Testing
import AidesCore

struct AppleBridgeTests {
    @Test func preservesRolesAndSeparatesDiscoveryFromDispatch() throws {
        let invocation = AppleInvocation(workspace: UUID(), origin: UUID(), host: UUID(), approver: UUID(),
            target: UUID(), area: UUID(), project: UUID(), component: "fixture", installation: UUID(),
            binding: UUID(), generation: UUID(), resource: "opaque", profile: "apple.calendar",
            operation: "list", input: .object([:]), mutation: false, caller: "agent")
        let offer = AppleBridgeReply(ticket: UUID())
        let encoded = try AppJSON.encoder().encode(offer)
        #expect(try AppJSON.decoder().decode(ComponentJSON.self, from: encoded).objectValue?.count == 1)
        let claim = AppleBridgeReply(ticket: offer.ticket, lease: UUID(), invocation: invocation, expires: .now)
        let response = try AppJSON.decoder().decode(AppleBridgeReply.self, from: AppJSON.encoder().encode(claim))
        #expect(response.ticket == offer.ticket)
        #expect(response.lease == claim.lease)
        #expect(response.invocation == invocation)
    }

    @Test func fileCopyBoundsDoNotDependOnOptionalSlashEscaping() throws {
        let data = Data(repeating:0xff,count:192 << 10)
        let input = ComponentJSON.object(["bytes":.string(data.base64EncodedString())])
        let extra = ComponentJSON.object(["bytes":.string((data + Data([0])).base64EncodedString())])
        let huge = ComponentJSON.object(["name":.string(String(repeating:"a",count:512 << 10))])
        #expect(try AppleInvocation.fitsInputBudget(input,profile:"apple.files",operation:"create"))
        #expect(try !AppleInvocation.fitsInputBudget(extra,profile:"apple.files",operation:"create"))
        #expect(try !AppleInvocation.fitsInputBudget(huge,profile:"apple.files",operation:"create"))
        for profile in ["apple.calendar",nil] {
            #expect(try AppleInvocation.fitsInputBudget(input,profile:profile,operation:"create") ==
                    (JSONEncoder().encode(input).count <= 512 << 10))
        }
    }

    @Test func discoveryCannotSpecifyPeerIdentity() throws {
        let status = AppleServiceStatus(profile: "apple.contacts", access: .limited, operations: ["search"])
        let caps = AppleCapabilities(os: "15", version: "0.8.1", session: .locked, services: [status])
        let call = AppleBridgeCall(.register, workspace: UUID(), session: UUID(), capabilities: caps)
        let encoded = try AppJSON.encoder().encode(call)
        #expect(try AppJSON.decoder().decode(ComponentJSON.self, from: encoded)["device"] == nil)
        #expect(try AppJSON.decoder().decode(AppleBridgeCall.self, from: encoded).capabilities == caps)
    }
}
