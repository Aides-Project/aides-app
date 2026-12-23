import AidesCore
import Foundation
import Testing
import Vapor
@testable import AidesServer

struct AppleBrokerContractTests {
    @Test func failClosedOnUnsupportedOrAmbiguousAdvertisements() throws {
        func validate(_ services: [AppleServiceStatus], version: String = "0.8.1") throws {
            let caps = AppleCapabilities(os: "15.0", version: version, session: .interactive, services: services)
            try AppleBridgeCall(.register, workspace: UUID(), session: UUID(), capabilities: caps).checkEnvelope()
        }
        let status = AppleServiceStatus(profile: "apple.calendar", access: .writeOnly, operations: ["create"])
        try validate([status])
        #expect(throws: Abort.self) { try validate([status], version: "0.8.0") }
        #expect(throws: Abort.self) { try validate([status, status]) }
        #expect(throws: Abort.self) {
            try validate([AppleServiceStatus(profile: "apple.contacts", access: .authorized, operations: ["delete"])])
        }
    }

    @Test func malformedProgressAndResultsDoNotAdvanceLeases() throws {
        let id = UUID(), session = UUID(), ticket = UUID(), lease = UUID()
        #expect(throws: Abort.self) { try AppleBridgeCall(.claim, workspace: id, session: session).checkEnvelope() }
        #expect(throws: Abort.self) {
            try AppleBridgeCall(.check, workspace: id, session: session, ticket: ticket).checkEnvelope()
        }
        #expect(throws: Abort.self) {
            try AppleBridgeCall(.poll, workspace: id, session: session, result: .init(failure: .unknown)).checkEnvelope()
        }
        let oversized = AppleResult(value: .object(["a": .string(String(repeating: "b", count: 1 << 20))]))
        let ambiguous = try JSONDecoder().decode(AppleResult.self, from: Data(#"{"value":{},"failure":"cancelled"}"#.utf8))
        for result in [oversized, ambiguous, AppleResult(value: .null)] {
            #expect(throws: Abort.self) {
                try AppleBridgeCall(.complete, workspace: id, session: session, ticket: ticket,
                                    lease: lease, result: result).checkEnvelope()
            }
        }
    }

    @Test func closedDispatchAndPickerShapes() throws {
        func validate(_ operation: String, _ input: CJ, caller: String = "view",
                      picker: Bool = false, mutation: Bool = false) throws {
            try AppleInvocation(workspace: UUID(), origin: UUID(), host: nil, approver: mutation ? UUID() : nil, target: UUID(),
                area: UUID(), project: nil, component: "fixture", installation: UUID(), binding: UUID(),
                generation: UUID(), resource: picker ? "" : "opaque", profile: "apple.calendar", operation: operation,
                input: input, mutation: mutation, authorization: picker, caller: caller).checkEnvelope()
        }
        let selection = CJ.object(["actions": .array([.string("create")])])
        try validate("selectSource", selection, picker: true)
        try validate("create", .object([:]), mutation: true)
        #expect(throws: AppleFailure.invalid) { try validate("list", .object(["path": .string("/test")])) }
        #expect(throws: AppleFailure.invalid) { try validate("create", .object([:])) }
        #expect(throws: AppleFailure.invalid) { try validate("selectSource", selection) }
        #expect(throws: AppleFailure.invalid) { try validate("selectSource", selection, caller: "agent", picker: true) }
        #expect(throws: AppleFailure.invalid) { try validate("list", .object([:]), caller: "widget") }
    }
}
