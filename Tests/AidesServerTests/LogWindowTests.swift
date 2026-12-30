import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct LogWindowTests {
    private func scan(_ bytes: Data, _ input: [String:CJ] = [:], tail: Int? = nil) throws -> LogWindow {
        try LogWindow(bytes: bytes, position: .init(), size: bytes.count, filter: LogFilter(.object(input)), tail: tail)
    }

    @Test func textAndJSONUseTheSameSanitizedQuery() throws {
        let rows = """
        \u{feff}2026-01-01T00:00:00Z ERROR [build] 编译失败
        {"time":"2026-01-01T00:00:00.123Z","level":"error","logger":"BUILD","msg":"解析失败","email":"nobody@example.test"}
        2026-01-01T00:05:00Z ERROR [build] 延迟失败
        2026-01-01T00:00:00Z INFO [build] 构建成功
        2026-01-01T00:00:00Z ERROR [other] 编译失败

        """
        let filter: [String:CJ] = ["level": .string("ERROR"), "source": .string("uil"), "keyword": .string("失败"),
            "from": .string("2026-01-01T01:00:00+01:00"), "to": .string("2026-01-01T00:00:02Z")]
        let result = try scan(Data(rows.utf8), filter)
        #expect(result.rows.map(\.number) == [1,2])
        #expect(result.rows.map(\.line.message) == ["编译失败","解析失败"])
        #expect(!result.more && !result.partial)
        #expect(throws: ComponentAdapterError.invalid) { try scan(Data(), ["level": .string("ish")]) }
        #expect(throws: ComponentAdapterError.invalid) { try scan(Data(), ["to": .string("yesterday")]) }
        #expect(throws: ComponentAdapterError.invalid) { try scan(Data(), ["limit": .int(101)]) }
        #expect(try scan(Data(rows.utf8), ["keyword": .string(".*")]).rows.isEmpty)
    }

    @Test func redactBeforeFilteringAndNeverProjectUnexpectedFields() throws {
        let extra = "syntheticOnly"
        let secrets = ["Name synthetic", "user synthetic", "sk-testExample", "Authorization: Bearer \(extra)", "Cookie: \(extra)", "X-Forwarded-For: \(extra)",
            "postgresql://admin:\(extra)@db", "uid=\(extra)", "email \(extra)@example.test",
            "PHONE=1234567890", "密码：\(extra)", "Bearer \(extra)", "token \(extra)", "https://example.test/\(extra)"]
        let bytes = Data((secrets.map { "ERROR \($0)\r\n" }.joined() +
            "{\"msg\":\"ok\",\"source\":\"password=\(extra)\",\"headers\":{\"x\":\"\(extra)\"}}\n").utf8)
        let rows = try scan(bytes).rows
        #expect(rows.count == secrets.count + 1)
        #expect(rows.dropLast().allSatisfy { $0.line.message == "[redacted]" })
        #expect(rows.last?.line.source == "[redacted]")
        #expect(rows.last?.line.message == "ok")
        #expect(try scan(bytes, ["keyword": .string(extra)]).rows.isEmpty)
    }

    @Test func protectValuesBeforeSearchingWithoutMaskingIsolatedLabels() throws {
        let plain = ["monkey", "token", "用户", "姓名", "credential", "key", "display name"]
        let lines = plain.map { "INFO [monkey] \($0)\n" }.joined()
        let rows = try scan(Data(lines.utf8)).rows
        #expect(rows.map(\.line.message) == plain)
        #expect(rows.allSatisfy { $0.line.source == "monkey" })
        let hidden = ["name Alex", "用户 小李", "姓名张三", "passport EZ321", "token short", "key xyz",
                      "customer 123", "private-key.pem", "132-58-0099", "github_pat_test", "/tmp/a"]
        let records = Data(hidden.map { "INFO \($0)\n" }.joined().utf8)
        #expect(try scan(records).rows.map(\.line.message) == hidden.map { _ in "[redacted]" })
        #expect(try scan(records, ["keyword":.string("Alex")]).rows.isEmpty)
    }

    @Test func incompleteValuesStayHiddenAcrossPagesAndTail() throws {
        let first = Data("INFO Authorization: Bearer\n".utf8)
        let rest = Data("tinyValue\nINFO ok\n".utf8)
        let query = try LogFilter(.object(["limit":.int(1)]))
        let page = try LogWindow(bytes:first,position:.init(),size:first.count,filter:query)
        let resumed = try LogWindow(bytes:rest,position:page.next,size:first.count + rest.count,filter:query)
        #expect(resumed.rows.first?.line.message == "[redacted]")
        let bytes = first + rest
        #expect(try scan(bytes,tail:2).rows.map(\.line.message) == ["[redacted]", "ok"])
        #expect(try scan(bytes,["keyword":.string("tinyValue")]).rows.isEmpty)
        let unaligned = try LogWindow(bytes:rest,position:.init(offset:18),size:18 + rest.count,
                                      filter:LogFilter(.object([:])))
        #expect(unaligned.partial && unaligned.rows.map(\.line.message) == ["ok"])
    }

    @Test func suppressedStartsCannotExposeValueFragments() throws {
        let overlong = String(repeating:"x", count:LogLine.maximum) + " key=\nshort\nINFO ok\n"
        let page = try scan(Data(overlong.utf8))
        #expect(page.partial && page.rows.map(\.line.message) == ["[redacted]", "ok"])
        let quoted = Data("token=\"first\nsecond\nlast\"\nINFO ok\n".utf8)
        #expect(try scan(quoted).rows.map(\.line.message) == ["[redacted]", "[redacted]", "[redacted]", "ok"])
        #expect(try scan(quoted,tail:2).rows.map(\.line.message) == ["[redacted]", "ok"])
        let block = Data("-----BEGIN PRIVATE KEY-----\nfirst\nlast\n-----END PRIVATE KEY-----\nINFO ok\n".utf8)
        #expect(try scan(block,tail:3).rows.map(\.line.message) == ["[redacted]", "[redacted]", "ok"])
    }

    @Test func boundedProgressAcrossOverlongInvalidAndSplitRecords() throws {
        let bytes = Data(repeating: 120, count: LogWindow.capacity)
        let first = try LogWindow(bytes: bytes, position: .init(), size: bytes.count + 8, filter: LogFilter(.object([:])))
        #expect(first.partial && first.more && first.next.discarding && first.rows.isEmpty)
        let rest = Data("secret\n".utf8) + Data([255,10]) + Data("WARN ok\nERROR Authorization: Bear".utf8)
        let second = try LogWindow(bytes: rest, position: first.next, size: bytes.count + rest.count,
                                   filter: LogFilter(.object([:])))
        #expect(second.rows.map(\.number) == [3])
        #expect(second.partial && !second.more && !second.next.discarding)
        #expect(second.next.offset == bytes.count + 17)
        let body = Data("ERROR Authorization: Bearer splitAcrossBlocks\n".utf8)
        let last = try LogWindow(bytes: body, position: second.next, size: second.next.offset + body.count,
                                 filter: LogFilter(.object([:])))
        #expect(last.rows.map(\.number) == [4])
        #expect(last.rows.first?.line.message == "[redacted]")
    }

    @Test func tailKeepsCompleteLinesAndSkipsInitialFragment() throws {
        let data = Data("1\n2\n3\n4\n5".utf8)
        let page = try scan(data, tail: 2)
        #expect(page.rows.map(\.number) == [3,4])
        #expect(page.next.offset == 8 && page.partial)
        let tail = try LogWindow(bytes: data, position: .init(offset: 1024), size: data.count + 1024,
                                 filter: LogFilter(.object([:])), tail: 100)
        #expect(tail.rows.map(\.line.message) == ["2","3","4"])
        #expect(tail.rows.allSatisfy { $0.number == 0 })
        let scanLimit = Data(String(repeating: "a\n", count: 1024).utf8)
        let limited = try scan(scanLimit, ["keyword": .string("missing")])
        #expect(limited.more && limited.rows.isEmpty && limited.next.offset == 1024)
    }
}
