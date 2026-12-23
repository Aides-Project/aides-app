import Foundation

/// A flat JSON grammar retains exact number spelling and rejects duplicate keys before dictionary creation.
final class TableJSON {
    private let bytes: [UInt8]
    private var index = 0
    init(_ source: String) { bytes = Array(source.utf8) }

    private func issue(_ code: String) -> TableIssue {
        let start = bytes.prefix(index)
        let offset = start.lastIndex(of: 10).map { $0 + 1 } ?? 0
        return TableIssue(code, start.count(where: { $0 == 10 }) + 1, index - offset + 1)
    }

    private func skip() {
        while index < bytes.count, [9, 10, 13, 32].contains(bytes[index]) { index += 1 }
    }

    private func take(_ byte: UInt8) -> Bool {
        skip()
        guard index < bytes.count, bytes[index] == byte else { return false }
        index += 1
        return true
    }

    private func string() throws -> String {
        guard take(34) else { throw issue("string") }
        let start = index - 1
        while index < bytes.count {
            let byte = bytes[index]
            index += 1
            if byte == 92, index < bytes.count { index += 1 }
            if byte == 34 {
                guard let value = try? JSONDecoder().decode(String.self, from: Data(bytes[start..<index])) else {
                    throw issue("string")
                }
                return value
            }
        }
        throw issue("quote")
    }

    private func value() throws -> TableCell {
        skip()
        guard index < bytes.count else { throw issue("value") }
        if bytes[index] == 34 { return try TableCell(string()) }
        if [91, 123].contains(bytes[index]) { throw issue("nested") }
        let start = index
        while index < bytes.count, ![9, 10, 13, 32, 44, 125].contains(bytes[index]) { index += 1 }
        guard index - start <= 65536 else { throw FormatFailure.limit }
        guard let value = TableCell.token(String(decoding: bytes[start..<index], as: UTF8.self)) else {
            throw issue("value")
        }
        return value
    }

    func parse() throws -> DataTable {
        var table = DataTable()
        let array = take(91)
        if !array { table.notices.append("singleRecord") }
        repeat {
            guard take(123) else { throw issue("record") }
            var keys = [String](), cells = [TableCell]()
            repeat {
                guard keys.count < 64 else { throw FormatFailure.limit }
                let key = try string()
                guard !keys.contains(key) else { throw issue("duplicate") }
                keys.append(key)
                guard take(58) else { throw issue("colon") }
                cells.append(try value())
            } while take(44)
            guard take(125) else { throw issue("record") }
            do { try table.append(keys, cells, line: 0) }
            catch let error as TableIssue { throw issue(error.code) }
        } while array && take(44)
        guard !array || take(93) else { throw issue("array") }
        skip()
        guard index == bytes.count else { throw issue("trailing") }
        return table
    }
}
