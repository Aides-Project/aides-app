import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct ProjectToolProposalTests {
    @Test func rejectsUnknownFieldsStaleHandlesAndPartialSets() throws {
        let valid = #"{"offer":"live","edits":[{"ref":"A","op":"modify","old":"a","new":"b"},{"ref":"B","op":"create","new":"hello"}]}"#
        func proposals(_ text: String) throws -> [ProjectToolProposal] {
            try ProjectToolProposal.decode(text, nonce: "live", offered: ["A", "B"])
        }
        let accepted = try proposals(valid)
        #expect(try accepted[1].candidate(original: nil) == "hello")
        #expect(throws: ProjectToolProposal.Invalid.self) { try accepted[1].candidate(original: "existing") }
        for (field, altered) in [
            ("live", "expired"), (#""B""#, #""A""#), (#""B""#, #""C""#),
            (#""hello""#, #"null"#), ("hello", #"\u0000"#),
            (#""old":"a""#, #""old":"a","\u006fld":"c""#),
            (#""new":"b""#, #""new":"b","approved":"yes""#),
            (#""new":"b""#, #""new":"b","name":"./other""#),
            (#",{"ref":"B","op":"create","new":"hello"}"#, "")
        ] {
            #expect(throws: ProjectToolProposal.Invalid.self) {
                try proposals(valid.replacingOccurrences(of: field, with: altered))
            }
        }
        for text in ["```\n" + valid + "\n```", valid + " done", String(valid.dropLast())] {
            #expect(throws: ProjectToolProposal.Invalid.self) { try proposals(text) }
        }
    }

    @Test func replacementUsesExactUniqueBytes() throws {
        func patch(_ old: String, _ new: String, in text: String) throws -> Data {
            let edit = ProjectToolProposal(reference: "A", kind: .modify, destination: nil, old: old, new: new)
            return Data(try #require(try edit.candidate(original: text)).utf8)
        }
        #expect(try patch("b\nc", "x\ny", in: "\u{feff}a\r\nb\r\nc\r\n") == Data("\u{feff}a\r\nx\r\ny\r\n".utf8))
        #expect(try patch("b", "x\n", in: "a b") == Data("a x".utf8))
        #expect(try patch("b\n", "x", in: "a b\n") == Data("a x\n".utf8))
        #expect(try patch("", "first\n", in: "") == Data("first\n".utf8))
        for (needle, text) in [("aa","aaa"), ("a","a b a"), ("é","e\u{301}"), ("", "a"), ("x","abc")] {
            #expect(throws: ProjectToolProposal.Invalid.self) { try patch(needle, "z", in: text) }
        }
    }

    @Test func movesConsumeBothEndpoints() throws {
        let proposal = #"{"offer":"v","edits":[{"ref":"A","op":"move","to":"B"}]}"#
        #expect(try ProjectToolProposal.decode(proposal, nonce: "v", offered: ["A","B"]).first?.destination == "B")
        #expect(throws: ProjectToolProposal.Invalid.self) {
            try ProjectToolProposal.decode(proposal, nonce: "v", offered: ["A","C"])
        }
    }
}
