#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct HomeInferenceBenchmarkTests {
    @Test func isolatedInputCanCompareOneCaseAcrossSeveralWindows() throws {
        let text = """
        {"id":"pair-1","evidence":["A","B"],"window":512}
        {"id":"pair-1","evidence":["A","B"],"window":8192}
        {"id":"pair-2","evidence":["甲","乙"]}
        """
        let cases = try HomeInferenceBenchmark.cases(Data(text.utf8))
        #expect(cases.map(\.id) == ["pair-1", "pair-1", "pair-2"])
        #expect(cases.map(\.window) == [512, 8192, nil])
        for invalid in ["", "{}", String(text.prefix { $0 != "\n" }) + "\n" + text,
                        #"{"id":"case","evidence":["a","b"],"window":3000}"#] {
            #expect(throws: (any Error).self) { try HomeInferenceBenchmark.cases(Data(invalid.utf8)) }
        }
    }

    @Test func adaptiveCoverageNeverLeaksIntoTheFixedComparisonArm() throws {
        let cases = try HomeInferenceBenchmark.cases(Data("""
        {"id":"pair","evidence":["A","B"]}
        {"id":"pair","evidence":["A","B"],"requiredEvidence":[2,1]}
        {"id":"pair","evidence":["A","B"],"window":4096}
        """.utf8))
        #expect(cases.map(\.policy) == ["default","adaptive","fixed"])
        for invalid in ["[]", "[0]", "[3]", "[1,1]", "[1],\"window\":4096"] {
            let json = #"{"id":"x","evidence":["A","B"],"requiredEvidence":\#(invalid)}"#
            #expect(throws: StorageError.self) { try HomeInferenceBenchmark.cases(Data(json.utf8)) }
        }
    }

    @Test func pinnedCandidateAndManualWindowsAreDistinct() throws {
        let cases = try HomeInferenceBenchmark.cases(Data("""
        {"id":"q","candidate":"queuedCorrection","evidence":["A","B"]}
        {"id":"q","candidate":"handoff","evidence":["A","B","C"]}
        {"id":"q","candidate":"connection","evidence":["A","B"]}
        """.utf8))
        #expect(cases.map(\.policy) == ["queuedCorrection", "handoff", "connection"])
        #expect(cases.map { $0.candidate?.expectedReason } == [.conflict, .ready, .blocked])
        for suffix in [#","window":2048"#, #","requiredEvidence":[1,2]"#] {
            let invalid = #"{"id":"q","candidate":"queuedCorrection","evidence":["A","B"]\#(suffix)}"#
            #expect(throws: StorageError.self) { try HomeInferenceBenchmark.cases(Data(invalid.utf8)) }
        }
    }

    @Test func isolatedOutputNeverClobbersExistingFiles() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "observations.jsonl")
        #expect(throws: StorageError.self) { try HomeInferenceBenchmark.temporaryPath("/Applications/aides.jsonl") }
        #expect(throws: StorageError.self) { try HomeInferenceBenchmark.temporaryPath(nil) }
        try HomeInferenceBenchmark.write(Data("first".utf8), to: file)
        #expect(throws: (any Error).self) { try HomeInferenceBenchmark.write(Data("second".utf8), to: file) }
        #expect(try String(contentsOf: file, encoding: .utf8) == "first")
    }
}
#endif
