import AidesCore
import Foundation
import Testing

struct ChatSourceTableTests {
    private func read(_ csv: String, schema: String? = nil, week: [Int]? = nil,
                      digest: String? = nil, pin: String = "R1", artifact: Bool = true) -> ChatSourceTable? {
        let bytes = Data(csv.utf8)
        var payload: [String: ComponentJSON] = [
            "key": .string("R1"), "sha256": .string(digest ?? ArtifactFormat.digest(bytes))
        ]
        if let schema { payload["types"] = .string(schema) }
        if let week { payload["week"] = .array(week.map { .number(Double($0)) }) }
        let block = MessageBlock(id: "src1:\(pin):digest:detail", kind: "table", fallback: "Data",
                                 payload: .object(payload), artifact: artifact ? .init(id: UUID(), revision: 1) : nil)
        return ChatSourceTable(block: block, csv: bytes)
    }

    @Test func canonicalCSVPreservesQuotesUnicodeAndZeroAndRejectsSubstitutions() throws {
        let csv = "\"name\",\"code\",\"minutes\"\r\n\"a,\"\"b\"\"🎵\",\"001\",\"0\"\r\n\"c\",\"234\",\"\"\r\n"
        let source = try #require(read(csv))
        #expect(source.table.rows == [[.string("a,\"b\"🎵"), .string("001"), .number(0)], [.string("c"), .string("234"), .null]])
        #expect(read(csv, digest: "incorrect") == nil)
        #expect(read(csv, pin: "R2") == nil)
        #expect(read(csv, artifact: false) == nil)
        #expect(read(csv, week: [0,0]) == nil)
        #expect(read(csv, week: [0,7]) == nil)
        #expect(read(csv, schema: "ss") == nil)
        #expect(read(String(csv.dropLast())) == nil)
        #expect(read(csv + "\"incomplete\"\r\n") == nil)
    }

    @Test func storageSchemaPreservesStringNumbersAndEmptyValues() throws {
        let data = "\"item\",\"count\"\r\n\"23\",\"0.0\"\r\n\"\",\"\"\r\n"
        let table = try #require(read(data, schema: "sns-")?.table)
        #expect(table.rows == [[.string("23"), .number(0)], [.string(""), .null]])
        #expect(read(data, schema: "-ns-") == nil)
    }
}
