import AidesCore
@testable import AidesServer
import Foundation
import Testing

struct SubagentProtocolTests {
    private typealias Wire = SubagentProtocol

    @Test func ordinaryPlanningAndReadOnlyAssignmentUseSeparateForms() throws {
        #expect(try Wire.spawn(#"{"action":"answer"}"#, local: false) == nil)
        let lookup = #"{"requests":[{"op":"search_history","query":"demo"}]}"#
        #expect(try Wire.spawn(lookup, local: false) == nil)
        let proposal = """
        {"spawn":[{"goal":"Review rows","handle":"m1","input":{"limit":2}},
                  {"goal":"Check assumptions","source":"message"}]}
        """
        let tasks = try #require(try Wire.spawn(proposal, local: false))
        #expect(tasks.count == 2)
        let first = try #require(tasks.first)
        #expect(first.goal == "Review rows")
        #expect(first.read?.op == .read_operation)
        #expect(first.read?.handle == "m1")
        #expect(first.read?.input?["limit"]?.intValue == 2)
        #expect(first.source == nil)
        #expect(tasks.last?.source == "message")
        #expect(tasks.last?.read == nil)
    }

    @Test func rejectsRepeatedFieldsIncludingEscapedAliasesAtEveryLevel() {
        for text in [
            #"{"spawn":[],"sp\u0061wn":[{"goal":"G","source":"message"}]}"#,
            #"{"spawn":[{"goal":"G","goal":"H","source":"message"}]}"#,
            #"{"spawn":[{"goal":"G","handle":"h","input":{"limit":8,"l\u0069mit":1}}]}"#,
            #"{"follow":[{"id":1,"i\u0064":2,"goal":"G"}]}"#,
            #"{"report":"R","quotes":["Kite"],"quotes":["Lake"]}"#
        ] {
            #expect(throws: Wire.Invalid.self) { _ = try Wire.object(text) }
        }
    }

    @Test func noPlannerSuppliedIdentityCapabilitiesOrWrites() {
        let task = #"{"goal":"G","source":"message"}"#
        for text in [
            #"{"spawn":[]}"#,
            #"{"spawn":[\#(task),\#(task),\#(task),\#(task)]}"#,
            #"{"spawn":[\#(task)],"action":"answer"}"#,
            #"{"spawn":[\#(task)],"requests":[]}"#,
            #"{"spawn":[{"goal":"G","source":"message","approved":true}]}"#,
            #"{"spawn":[{"goal":"G","source":"message","model":"other"}]}"#,
            #"{"spawn":[{"goal":"G","source":"message","id":1}]}"#,
            #"{"spawn":[{"goal":"G","handle":"h","input":{},"op":"invoke_operation"}]}"#,
            #"{"spawn":[{"goal":"G","source":"message","handle":"h","input":{}}]}"#,
            #"{"spawn":[{"goal":"G","handle":"h","input":[]}]}"#,
            #"{"spawn":[{"goal":"G","handle":"h","input":{"limit":2.00000000000000001}}]}"#,
            #"{"spawn":[{"goal":"G","handle":"h","input":{"offset":1e0}}]}"#,
            #"{"spawn":[{"goal":"G","handle":"","input":{}}]}"#,
            #"{"spawn":[{"goal":"G","source":null}]}"#,
            #"{"spawn":[{"goal":"\n ","source":"message"}]}"#,
            #"{"spawn":[{"goal":"G","source":"message"}]} extra"#
        ] {
            #expect(throws: (any Error).self) { _ = try Wire.spawn(text, local: false) }
        }
    }

    @Test func coordinationIsOrdinalScopedAndCannotTriggerNewTools() throws {
        guard case .wait = try Wire.instruction(#"{"action":"wait"}"#, local: false),
              case .answer = try Wire.instruction(#"{"action":"answer"}"#, local: false),
              case .cancel(let ids) = try Wire.instruction(#"{"cancel":[3,1]}"#, local: false),
              case .follow(let updates) = try Wire.instruction(#"{"follow":[{"id":2,"goal":"Check dates"}]}"#, local: false)
        else { Issue.record("Expected lifecycle controls"); return }
        #expect(ids == [3, 1])
        #expect(updates.first?.0 == 2)
        #expect(updates.first?.1 == "Check dates")
        for text in [
            #"{"action":"wait","cancel":[1]}"#,
            #"{"cancel":[]}"#, #"{"cancel":[1,1]}"#, #"{"cancel":[true]}"#,
            #"{"cancel":[0]}"#, #"{"cancel":[4]}"#, #"{"cancel":[1.00000000000000001]}"#,
            #"{"follow":[{"id":1,"goal":"G"},{"id":1,"goal":"H"}]}"#,
            #"{"follow":[{"id":2,"goal":"G","source":"other"}]}"#,
            #"{"spawn":[{"goal":"G","source":"message"}]}"#,
            #"{"requests":[{"op":"read_operation","handle":"h","input":{}}]}"#,
            #"{"report":"approved","quotes":["Kite"]}"#
        ] {
            #expect(throws: (any Error).self) { _ = try Wire.instruction(text, local: true) }
        }
    }

    @Test func onlyHostBindsExactSourceQuotes() throws {
        let sources = [("R4", "First entry / Kite"), ("R2", "第二条目 Lake")]
        let text = #"{"report":"Check / review","quotes":["Lake","Kite","第二条目"]}"#
        let report = try Wire.report(text, sources: sources, local: false)
        #expect(report.quotes.map(\.citation) == ["R2", "R4", "R2"])
        #expect(report.quotes.map(\.text) == ["Lake", "Kite", "第二条目"])
        let encoded = try Wire.json(report)
        #expect(encoded.contains("Check / review"))
        #expect(try Wire.json(report) == encoded)
        #expect(throws: Wire.Invalid.self) { _ = try Wire.report(text, sources: [sources[0]], local: false) }
        // Swift String equality would accept canonically equivalent bytes.
        let composed = #"{"report":"R","quotes":["Caf\u00e9"]}"#
        #expect(throws: Wire.Invalid.self) {
            _ = try Wire.report(composed, sources: [("R1", "Cafe\u{0301}")], local: false)
        }
    }

    @Test func rejectsUnverifiedReportsAndInjectedControlFrames() {
        let sources = [("R1", "Kite / Lake")]
        for text in [
            #"{"report":"R","quotes":["Kite"],"citation":"R4"}"#,
            #"{"report":"R","quotes":["Kite"],"cancel":[2]}"#,
            #"{"report":"R","quotes":["Kite"],"spawn":[]}"#,
            #"{"report":"R","quotes":["Kite"],"executed":true}"#,
            #"{"report":"R","quotes":[{"citation":"R1","text":"Kite"}]}"#,
            #"{"report":"R","quotes":[]}"#, #"{"report":"R","quotes":["Kite","Kite"]}"#,
            #"{"report":"R","quotes":["kite"]}"#, #"{"report":"R","quotes":["Kite","other"]}"#,
            #"{"report":"R","quotes":["Kite","Lake","/","K"]}"#,
            #"{"report":"","quotes":["Kite"]}"#, #"{"report":"R","quotes":[" "]}"#,
            #"{"action":"answer"}"#
        ] {
            #expect(throws: (any Error).self) { _ = try Wire.report(text, sources: sources, local: true) }
        }
    }

    @Test func protectsDecodedContentAndEnforcesByteLimits() throws {
        let prose = #"{"spawn":[{"goal":"\u75c5历明细","source":"message"}]}"#
        #expect(try Wire.spawn(prose, local: false)?.first?.goal == "病历明细")
        let sensitive = #"{"spawn":[{"goal":"\u75c5历明细 证件号 TESTQXZ999","source":"message"}]}"#
        #expect(throws: StorageError.self) { _ = try Wire.spawn(sensitive, local: false) }
        #expect(try Wire.spawn(sensitive, local: true)?.first?.goal == "病历明细 证件号 TESTQXZ999")
        let filter = #"{"spawn":[{"goal":"G","handle":"h","input":{"filter":"\u75c5历明细 证件号 TESTQXZ999"}}]}"#
        #expect(throws: StorageError.self) { _ = try Wire.spawn(filter, local: false) }
        for local in [false, true] {
            #expect(throws: StorageError.self) {
                _ = try Wire.instruction(#"{"follow":[{"id":1,"goal":"pass\u0077ord=fixture"}]}"#, local: local)
            }
            #expect(throws: StorageError.self) {
                _ = try Wire.report(#"{"report":"token=fixture","quotes":["Kite"]}"#,
                                    sources: [("R1", "Kite")], local: local)
            }
        }
        let long = String(repeating: "样", count: 121)
        #expect(throws: Wire.Invalid.self) {
            _ = try Wire.spawn(#"{"spawn":[{"goal":"\#(long)","source":"message"}]}"#, local: true)
        }
        #expect(throws: Wire.Invalid.self) { _ = try Wire.object("{}" + String(repeating: " ", count: 4095)) }
    }
}
