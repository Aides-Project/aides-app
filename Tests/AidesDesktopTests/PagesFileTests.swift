import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

/// Real scoped bookmarks in an in-memory vault and real file coordination.
/// Pages transport and native archive payloads are synthetic.
@MainActor
struct PagesFileTests {
    @Test func selectedSourceSurvivesReopenAndExclusivePublication() async throws {
        let sample = FileDeviceSample()
        try sample.setup()
        defer { sample.cleanup() }
        let choice = try sample.choice()
        let source = try #require(choice.document)
        let original = try Data(contentsOf: source)
        let access = try IWorkAccess(vault: sample.vault(), protected: { [] })
        let record = try await IWorkBookmark.create(choice, request: sample.selection(["inspect", "replace"]),
                                                   target: .pages, access: access)
        let name = "December 月报.pages"
        let input = ComponentJSON.object(["part": .string("body"), "name": .string(name),
                                         "version": .string(record.version), "find": .string("月报"), "text": .string("12月")])
        let call = sample.work("replace", record.grant.resource.uuidString, input: input)
        let request = AppleServiceRequest(invocation: call, expires: .now.addingTimeInterval(60), validate: {})
        let plan = try PagesPlan(operation: call.operation, input: call.input)
        let expected = try IWorkSample.archive([("Data/sample.txt", Data("12月".utf8))])
        let receipt = try await IWorkFiles.run(request, target: .pages, access: access, source: true,
                                               version: plan.version, name: plan.name) { stage in
            let staged = try #require(stage.document)
            #expect(staged != source)
            #expect(try Data(contentsOf: staged) == original)
            let f = try PagesFixture()
            f.stage = stage
            f.nativeBytes = expected
            let transaction = PagesTransaction(plan: plan, generation: call.generation, version: stage.version,
                                               document: staged, image: nil, output: stage.output)
            try await stage.check()
            _ = try f.session(call.operation).run { try transaction.perform($0) }
            #expect(f.closed == ["staged", "reopened"])
            #expect(try await stage.readOutput() == expected)
            return try await stage.publish()
        }
        #expect(receipt.state == .local)
        #expect(try Data(contentsOf: source) == original)
        #expect(try Data(contentsOf: sample.root.appending(path: name)) == expected)
        await #expect(throws: AppleFailure.conflict) {
            try await IWorkFiles.run(request, target: .pages, access: access, source: true,
                                     version: plan.version, name: plan.name) { _ in
                Issue.record("An occupied filename reached Pages")
            }
        }
    }
}
