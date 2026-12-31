import AidesCore
import Foundation

enum ChatTableGroup: Hashable, Sendable {
    case all, weekdays, weekend
    case category(Int, String)

    func matches(_ row: ChatTable.Row, week: [Int]?) -> Bool {
        switch self {
        case .all: return true
        case .weekdays, .weekend:
            guard let week, week.indices.contains(row.id) else { return false }
            return (week[row.id] >= 5) == (self == .weekend)
        case .category(let index, let name):
            return row.cells.indices.contains(index) && row.cells[index] == .string(name)
        }
    }

    static func categories(_ table: ChatTable) -> [Self] {
        let names = ["group", "category", "series", "分组", "分类", "系列"]
        guard let index = table.columns.firstIndex(where: { names.contains($0.lowercased()) }) else { return [] }
        var seen = Set<String>()
        var groups: [Self] = []
        for row in table.rows {
            guard let name = row[index].stringValue, !name.isEmpty, name.count <= 80 else { return [] }
            if seen.insert(name).inserted { groups.append(.category(index, name)) }
            if groups.count > 32 { return [] }
        }
        return groups.count > 1 ? [.all] + groups : []
    }
}

/// Never re-index rows after filtering. Missing days are metadata, not
/// selectable rows, and a missing cell is never counted as a recorded zero.
struct ChatTableProjection: Sendable {
    let rows: [ChatTable.Row]
    let groups: [ChatTableGroup]
    let totals: [Total]

    struct Total: Equatable, Sendable {
        let column: String
        let amount: String?
        let missing: Int
        let subtotal: Bool

        func label(language: AppLanguage = DesktopLocalization.shared.language) -> String {
            // Only the familiar minute unit has a host-supplied short label.
            // Keep every other source column and currency exactly as received.
            let name = ["minutes", "分钟"].contains(column.lowercased())
                ? L10n.text("min", id: "chatTable.minuteUnit", language: language) : column
            guard let amount else {
                guard missing > 0 else { return "" }
                return L10n.plural("chatTable.allMissing", count: missing, values: [name], language: language)
            }
            // Format the exact decimal only for display, never through Double.
            let number = Decimal(string: amount, locale: Locale(identifier: "en_US_POSIX"))?
                .formatted(.number.locale(language.resolved.locale).precision(.significantDigits(1...38))) ?? amount
            let sum = subtotal
                ? L10n.text("Subtotal \(number) \(name)", id: "chatTable.subtotal", language: language)
                : L10n.text("Total \(number) \(name)", id: "chatTable.total", language: language)
            guard missing > 0 else { return sum }
            return L10n.plural("chatTable.someMissing", count: missing, values: [sum], language: language)
        }
    }

    init(table: ChatTable, source: ChatSourceTable?, filters: [Int: String], sort: [ChatTable.Sort],
         group: ChatTableGroup) {
        let projected = table.project(filters: filters, sort: sort)
        guard let source else {
            rows = projected
            groups = []
            totals = []
            return
        }
        rows = projected.filter { group.matches($0, week: source.week) }
        groups = source.week == nil ? ChatTableGroup.categories(table) : [.all, .weekdays, .weekend]
        var absent = 0
        if let days = source.week, filters.isEmpty {
            let expected = group == .weekend ? 2 : group == .weekdays ? 5 : 7
            absent = max(0, expected - (group == .all ? days.count : rows.count))
        }
        totals = Self.sums(table: table, rows: rows, absent: absent,
                           filtered: !filters.isEmpty || group != .all)
    }

    private static func sums(table: ChatTable, rows: [ChatTable.Row], absent: Int, filtered: Bool) -> [Total] {
        guard !rows.isEmpty || absent > 0 else { return [] }
        let names = table.columns.map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
        let units = names.indices.filter {
            ["currency","currency_code","currency code","币种","货币","货币代码","unit","units","单位"].contains(names[$0])
        }
        guard units.count <= 1 else { return [] }
        var unit: String?
        if let i = units.first {
            guard let first = rows.first?.cells[i].stringValue, !first.isEmpty,
                  rows.allSatisfy({ $0.cells[i].stringValue == first }) else { return [] }
            unit = first
        }
        let additive = ["minutes","hours","seconds","count","quantity","sum","value","amount","cost",
                        "分钟","小时","秒","次数","数量","金额","费用","支出"]
        // Source-provided subtotal rows must not be added to their own details.
        let markers = ["total", "subtotal", "grand total", "合计", "小计", "总计"]
        guard !rows.contains(where: { row in row.cells.contains { cell in
            guard let value = cell.stringValue else { return false }
            return markers.contains(value.trimmingCharacters(in: .whitespaces).lowercased())
        } }) else { return [] }
        return names.indices.compactMap { index -> Total? in
            guard additive.contains(names[index]) else { return nil }
            var total = Decimal.zero
            var missing = absent
            let locale = Locale(identifier: "en_US_POSIX")
            for row in rows {
                let cell = row.cells[index]
                if cell == .null { missing += 1; continue }
                guard case .number = cell, var value = Decimal(string: ChatTable.text(cell), locale: locale) else { return nil }
                var sum = Decimal.zero
                guard NSDecimalAdd(&sum, &total, &value, .plain) == .noError else { return nil }
                total = sum
            }
            let amount = missing == rows.count + absent ? nil : NSDecimalNumber(decimal: total).stringValue
            let column = table.columns[index] + (unit.map { " (\($0))" } ?? "")
            return Total(column: column, amount: amount, missing: missing,
                         subtotal: filtered || missing > 0 || table.totalRows != rows.count)
        }
    }
}
