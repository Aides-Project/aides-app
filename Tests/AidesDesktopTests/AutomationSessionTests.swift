import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

struct AutomationSessionTests {
    typealias D = AutomationDescriptor

    private let fakeDocument = AEObject.application.child(.document, .id("synthetic"))
    private let folder = AEObject.application.child(.account, .id("account")).child(.folder, .id("folder"))

    private func pages(preflight: @escaping (Bool) throws -> Void = { _ in },
                       _ send: @escaping AutomationSession.Transport) throws -> AutomationSession {
        try AutomationSession(target: .pages, operation: "create", files: [], notes: nil,
                              terms: ["cpar"], preflight: preflight, transport: send)
    }

    @Test func onlyHostEventAndLiteralValuesAreEncoded() throws {
        var commands = [AutomationCommand]()
        let text = "演示 — \"; tell application \"Other\" to quit"
        let session = try pages { command, params in
            commands.append(command)
            let event = command.descriptor(to: 1001, parameters: params)
            if command == .make { return try D.aeReference(fakeDocument) }
            if command == .set {
                #expect(event.eventClass == automationCode("core"))
                #expect(event.eventID == automationCode("setd"))
                #expect(event.paramDescriptor(forKeyword: automationCode("data"))?.stringValue == text)
                #expect(event.paramDescriptor(forKeyword: keyDirectObject)?.descriptorType == typeObjectSpecifier)
            }
            return D(string: text)
        }
        try session.run { ae in
            let document = try ae.make(.document)
            try ae.set(.bodyText, of: document, to: .text(text))
            try ae.confirm(try ae.get(.bodyText, of: document).text() == text)
        }
        #expect(commands == [.make, .set, .get])
        #expect(throws: AppleFailure.revoked) { try session.read(fakeDocument) }
    }

    @Test func cannotEscalateInspectionOrRetarget() throws {
        let session = try AutomationSession(target: .numbers, operation: "inspect", files: [], notes: nil,
                                            terms: [], preflight: { _ in }) { _, _ in
            Issue.record("A refused transaction must not reach a target")
            return .null()
        }
        #expect(throws: AppleFailure.unauthorized) { try session.make(.document) }
        #expect(throws: AppleFailure.unauthorized) { try session.count(.document) }
        #expect(throws: AppleFailure.unauthorized) { try session.get(.id, of: fakeDocument) }
        #expect(throws: AppleFailure.unauthorized) { try session.show(folder) }
        #expect(throws: AppleFailure.unsupported) {
            try AutomationSession(target: .shortcuts, operation: "run", files: [], notes: nil,
                                  terms: [], preflight: { _ in }, transport: { _, _ in .null() })
        }
        #expect(throws: AppleFailure.unsupported) {
            try AutomationSession(target: .pages, operation: "run", files: [], notes: nil,
                                  terms: [], preflight: { _ in }, transport: { _, _ in .null() })
        }
    }

    @Test func writeMustHaveFreshReadBack() throws {
        for failure in ["none", "stale", "false", "revoked", "timeout"] {
            var count = 0
            let session = try pages(preflight: { _ in
                if failure == "revoked" && count > 0 { throw AppleFailure.revoked }
            }) { action, _ in
                count += 1
                if failure == "timeout" { throw AppleFailure.timeout }
                return action == .make ? try D.aeReference(fakeDocument) : D(string: "new")
            }
            #expect(throws: AppleFailure.unknown) {
                try session.run { ae in
                    let doc = try ae.make(.document)
                    if failure != "none" { _ = try ae.get(.name, of: doc) }
                    if failure == "stale" { try ae.set(.bodyText, of: doc, to: .text("more")) }
                    try ae.confirm(failure != "false")
                }
            }
            if failure == "timeout" || failure == "revoked" { #expect(count == 1) }
        }
    }

    @Test func readFailsClosedWhenLockedOrLeaseRevoked() throws {
        for failure in [AppleFailure.headless, .locked, .revoked, .cancelled, .timeout] {
            let session = try pages(preflight: { _ in throw failure }) { _, _ in
                Issue.record("No events when preflight fails")
                return .null()
            }
            #expect(throws: failure) { try session.run { try $0.make(.document) } }
        }
        #expect(AutomationCommand.failure(errAEEventNotPermitted) == .unauthorized)
        #expect(AutomationCommand.failure(errAETimeout) == .timeout)
        #expect(AutomationCommand.failure(errAENoUserInteraction) == .busy)
        #expect(AutomationCommand.failure(errAENoSuchObject) == .conflict)
    }

    @Test func notesCannotUseAnIndexToBypassIdentityOrReadLockedContent() throws {
        for condition in ["locked", "shared", "attachment", "other"] {
            let note = folder.child(.note, .id("noteID"))
            var commands = [AutomationCommand]()
            let session = try AutomationSession(
                target: .notes, operation: "append", files: [], notes: .folder(account: "account", folder: "folder"),
                terms: [], preflight: { _ in }
            ) { action, params in
                commands.append(action)
                if action == .count { return D(int32: condition == "attachment" ? 1 : 0) }
                let field = params["----"]?.forKeyword(automationCode("seld"))?.typeCodeValue
                switch field {
                case automationCode("ID  "): return D(string: "noteID")
                case automationCode("cntr"): return try D.aeReference(condition == "other" ? folder.parent.child(.folder, .id("other")) : folder)
                case automationCode("pwpr"): return D(boolean: condition == "locked")
                case automationCode("shrd"): return D(boolean: condition == "shared")
                default: Issue.record("Unexpected access"); return .null()
                }
            }
            #expect(throws: AppleFailure.invalid) {
                try session.get(.body, of: folder.child(.note, .index(1)))
            }
            #expect(commands.isEmpty)
            if condition == "locked" || condition == "other" {
                #expect(throws: AppleFailure.unauthorized) { try session.get(.plaintext, of: note) }
            }
            #expect(throws: AppleFailure.unauthorized) {
                try session.set(.body, of: note, to: .text("synthetic"))
            }
            #expect(!commands.contains(.set))
        }
    }

    @Test func serialPerTargetSurvivesAsyncSuspension() async throws {
        actor Monitor {
            var active = 0
            var entries = 0
            func enter() { active += 1; entries += 1; #expect(active == 1) }
            func exit() { active -= 1 }
        }
        let lane = AutomationLane()
        let monitor = Monitor()
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 1...4 {
                group.addTask {
                    try await lane.run(.notes) {
                        await monitor.enter()
                        try await lane.run(.pages) { try await Task.sleep(for: .milliseconds(8)) }
                        await monitor.exit()
                    }
                }
            }
            try await group.waitForAll()
        }
        #expect(await monitor.entries == 4)
    }
}
