import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct AppleRequestTimeoutTests {
    typealias JSON = ComponentJSON
    private let area = UUID()
    private let workspace = UUID()
    private let approval = JSON.string(UUID().uuidString)

    private var page: JSON {
        .object(["id": .string("page"), "enabled": .bool(true), "kind": .string("view"),
                 "version": .number(1), "area": .string(area.uuidString), "installation": .string("test"),
                 "connector": .string("source"), "connectorVersion": .number(1)])
    }

    private func catalog(apple: Bool = true, legacy: Bool = false) -> JSON {
        let connector = JSON.object(["id": .string("source"), "kind": .string("connector"),
            "enabled": .bool(true), "version": .number(1), "area": .string(area.uuidString),
            "installation": .string("test")])
        let source = JSON.object(["profile": .string("apple.translation"), "device": .string(UUID().uuidString),
                                  "actions": .array([.string("translate"), .string("download")])])
        let item = JSON.object(["id": .string("test"), "hostRequirements": .object(["apple": .number(1)])])
        return .object(["revision": .number(1), "workspaceID": .string(workspace.uuidString),
            "hostCapabilities": HostCapability.capabilities(for: legacy ? "0.8.0" : "0.8.1"),
            "installations": .array([item]), "bindings": .array([page, connector.updating("apple", apple ? source : nil)])])
    }

    @Test func onlyExecutionBudgetOutlastsBrokerAndBothSessionsStayEphemeral() {
        let standard = ServerClient.session(), long = ServerClient.session(waitingForApple: true)
        #expect(standard !== long)
        #expect(standard.configuration.timeoutIntervalForRequest == 35)
        #expect(standard.configuration.timeoutIntervalForResource == 45)
        let budget = long.configuration.timeoutIntervalForRequest
        #expect(budget > AppleInvocation.executionTimeout)
        #expect(long.configuration.timeoutIntervalForResource > budget)
        #expect(long.configuration.timeoutIntervalForResource <= AppleInvocation.executionTimeout + 30)
        for session in [standard, long] {
            #expect(session.configuration.urlCredentialStorage == nil)
            #expect(session.configuration.urlCache == nil)
            #expect(!session.configuration.httpShouldSetCookies)
            #expect(session.delegate is URLSessionTaskDelegate)
        }
    }

    @Test(arguments: [true, false])
    func pairedApprovalAndInvocationUseTheBoundSourceOnly(apple: Bool) async throws {
        var budgets = [Bool]()
        let client = ComponentClient(area: area) { body, waitingForApple in
            budgets.append(waitingForApple)
            #expect(body["waitingForApple"] == nil)
            if body["action"] == .string("catalog") { return catalog(apple: apple) }
            #expect(body["workspaceID"] == .string(workspace.uuidString))
            return .object(["status": .string("ok")])
        }
        await client.refresh()
        _ = try await client.pageRequest("invoke", binding: page, fields: ["operation": .string("translate")])
        _ = try await client.pageRequest("invoke", binding: page, fields: ["operation": .string("translate-text")])
        _ = try await client.pageRequest("approve", binding: page,
            fields: ["approval": approval, "allow": .bool(true), "reviewDigest": .string(String(repeating: "d", count: 64))])
        for action in ["pickup", "inspect", "cancel"] {
            _ = try await client.pageRequest("approve", binding: page, fields: ["approval": approval, action: .bool(true)])
        }
        _ = try await client.pageRequest("approve", binding: page, fields: ["approval": approval, "allow": .bool(false)])
        #expect(budgets == [false, apple, false, apple, false, false, false, false])
    }

    @Test func legacyHostCannotDispatchOrFallBack() async {
        let client = ComponentClient(area: area) { body, _ in
            #expect(body["action"] == .string("catalog"))
            return catalog(legacy: true)
        }
        await client.refresh()
        await #expect(throws: ComponentPage.Invalid.self) {
            try await client.pageRequest("invoke", binding: page, fields: ["operation": .string("translate")])
        }
    }

    @Test(arguments: ["invalidate", "cancel", "timeout"])
    func lateOrLostApprovedResultIsNeverReplayed(_ interruption: String) async throws {
        var attempts = 0
        var pending: CheckedContinuation<JSON, Error>?
        let client = ComponentClient(area: area) { body, waitingForApple in
            if body["action"] == .string("catalog") { return catalog() }
            #expect(waitingForApple)
            attempts += 1
            guard attempts == 1 else { throw ServerError.invalidResponse }
            return try await withCheckedThrowingContinuation { pending = $0 }
        }
        await client.refresh()
        let task = Task {
            try await client.pageRequest("approve", binding: page, fields: ["approval": approval, "allow": .bool(true)])
        }
        for _ in 0..<200 where pending == nil { try await Task.sleep(for: .milliseconds(10)) }
        let response = try #require(pending)
        if interruption == "timeout" {
            response.resume(throwing: URLError(.timedOut))
            await #expect(throws: URLError.self) { try await task.value }
        } else {
            if interruption == "cancel" { task.cancel() } else { client.invalidate() }
            response.resume(returning: .object(["status": .string("ok")]))
            await #expect(throws: CancellationError.self) { try await task.value }
        }
        #expect(attempts == 1)
    }
}
