import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

struct ShortcutFixture: Sendable {
    let workspace = UUID(), area = UUID(), installation = UUID(), binding = UUID(), generation = UUID(), target = UUID()
    let item = ShortcutIdentity(id: UUID(), name: "Notes (test) 📎")
    var scope = ShortcutScope(input: .text, output: .text, purpose: "整理测试资料", actions: ["inspect", "run"])

    func call(_ operation: String = "run", _ input: ComponentJSON = .object([:]), resource: String = "",
              device: UUID? = nil, generation: UUID? = nil, approved: Bool = true, caller: String = "view") -> AppleInvocation {
        AppleInvocation(workspace: workspace, origin: UUID(), host: UUID(),
                        approver: operation == "run" && approved ? UUID() : nil, target: device ?? target, area: area,
                        project: nil, component: "test-shortcuts", installation: installation, binding: binding,
                        generation: generation ?? self.generation, resource: resource, profile: "apple.shortcuts",
                        operation: operation, input: input, mutation: operation == "run",
                        authorization: operation == "selectSource", caller: caller)
    }
}

struct ShortcutContractTests {
    let f = ShortcutFixture()

    @Test func listingOnlyAcceptsUnambiguousRows() throws {
        let item = f.item
        let row = "\(item.name) (\(item.id))\n"
        func parse(_ text: String) throws -> [ShortcutIdentity] { try ShortcutIdentity.parse(Data(text.utf8)) }
        #expect(try parse(row) == [item])
        #expect(try parse(row + "--help (\(UUID()))\n") == [item])
        #expect(try parse(row + "\(item.name) (\(UUID()))\n").isEmpty)
        #expect(try parse(row + "\(item.id) (\(UUID()))\n").isEmpty)
        for malformed in [row + row, "new\nline (\(UUID()))", "unidentified", "a (not-a-UUID)", "\n" + row] {
            #expect(throws: (any Error).self) { try parse(malformed) }
        }
        #expect(throws: AppleFailure.tooLarge) { try ShortcutIdentity.parse(Data(count: ShortcutIdentity.listLimit + 1)) }
    }

    @Test func identityDeviceVersionAndGenerationArePinned() throws {
        let item = f.item
        let resource = try f.scope.reference(for: item, version: "10.0", call: f.call())
        #expect(!resource.contains(item.id.uuidString))
        #expect(!resource.contains(item.name))
        let call = f.call(resource: resource)
        #expect(try ShortcutScope.decode(call) == f.scope)
        #expect(try f.scope.resolve(in: [item], version: "10.0", call: call) == item)
        for stale in [[], [ShortcutIdentity(id: item.id, name: "changed")],
                      [ShortcutIdentity(id: UUID(), name: item.name)]] {
            #expect(throws: AppleFailure.conflict) { try f.scope.resolve(in: stale, version: "10.0", call: call) }
        }
        #expect(throws: AppleFailure.conflict) { try f.scope.resolve(in: [item], version: "10.1", call: call) }
        for other in [f.call(resource: resource, device: UUID()), f.call(resource: resource, generation: UUID()),
                      f.call(resource: resource.replacingOccurrences(of: ".text.", with: ".file."))] {
            #expect(throws: AppleFailure.conflict) { try f.scope.resolve(in: [item], version: "10.0", call: other) }
        }
        let readonly = ShortcutScope(input: .none, output: .none, purpose: "Inspect", actions: ["inspect"])
        let ref = try readonly.reference(for: item, version: "10.0", call: f.call())
        #expect(throws: AppleFailure.unauthorized) { try ShortcutScope.decode(f.call(resource: ref)) }
    }

    @Test func strictRequestAndOutputBudget() throws {
        let text = "--verbose\n$(untrusted) & ✅"
        let valid = ComponentJSON.object(["text": .string(text)])
        #expect(try f.scope.textInput(f.call("run", valid)) == Data(text.utf8))
        #expect(throws: AppleFailure.unauthorized) { try f.scope.textInput(f.call("run", valid, approved: false)) }
        #expect(throws: AppleFailure.invalid) { try f.scope.textInput(f.call("run", valid, caller: "agent")) }
        for invalid in [ComponentJSON.object([:]), .object(["text": .string("\0")]),
                        .object(["text": .bool(true)]), .object(["name": .string("test"), "text": .string("x")])] {
            #expect(throws: AppleFailure.invalid) { try f.scope.textInput(f.call("run", invalid)) }
        }
        let big = ComponentJSON.object(["text": .string(String(repeating: "a", count: 4097))])
        #expect(throws: AppleFailure.tooLarge) { try f.scope.textInput(f.call("run", big)) }
        #expect(try f.scope.result(Data(text.utf8))["text"] == .string(text))
        for bytes in [Data([255]), Data([0]), Data(repeating: 65, count: ShortcutScope.outputLimit + 1)] {
            #expect(throws: AppleFailure.unknown) { try f.scope.result(bytes) }
        }
    }
}
