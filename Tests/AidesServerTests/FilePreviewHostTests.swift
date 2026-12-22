import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct FilePreviewHostTests {
    @Test func strictBoundedTablePreservesRawValues() throws {
        let csv = "001,\"a\nb\",\"1\"\"2\"\n=1+2,,"
        let table = try FilePreviewHost.table(csv,separator:",")
        #expect(table["rows"] == .array([
            .array([.string("001"),.string("a\nb"),.string("1\"2")]),
            .array([.string("=1+2"),.string(""),.string("")])
        ]))
        for csv in ["abc\"", "\"abc", "\"abc\"d"] {
            #expect(throws: ComponentAdapterError.invalid) { try FilePreviewHost.table(csv,separator:",") }
        }
        for csv in [String(repeating:"\n",count:101),String(repeating:",",count:24),String(repeating:"a",count:4097)] {
            #expect(throws: ComponentAdapterError.limit) { try FilePreviewHost.table(csv,separator:",") }
        }
    }

    @Test func diffCarriesDistinctLineNumbersAndRejectsBinaryAndBidiControls() throws {
        let diff = try FilePreviewHost.difference("a\nb\nc", "a\nc\nx", original:"old.txt")
        #expect(diff["changes"] == .array([
            .object(["op":.string("-"),"line":.int(2),"text":.string("b")]),
            .object(["op":.string("+"),"line":.int(3),"text":.string("x")])
        ]))
        #expect(throws: ComponentAdapterError.limit) {
            try FilePreviewHost.difference("",String(repeating:"\n",count:512),original:"old.txt")
        }
        #expect(try FilePreviewHost.plainText(Data("你好\r\nworld".utf8)) == "你好\nworld")
        for bytes in [Data([0xff]),Data([0]),Data("\u{202e}exe.txt".utf8)] {
            #expect(throws: ComponentAdapterError.invalid) { try FilePreviewHost.plainText(bytes) }
        }
    }
}
