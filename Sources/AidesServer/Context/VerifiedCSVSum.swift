import Foundation

extension VerifiedReplyTable {
    /// Sum exactly one complete CSV column. A proposed header is an index,
    /// never a formula, a row filter, an alias or a unit conversion.
    func checkedSum(column: String, chinese: Bool) -> String? {
        let headers = columns.map(Self.normalizedCell)
        guard storageTypes == nil, column.utf8.count <= 64,
              column.wholeMatch(of: /[\p{L}][\p{L}0-9_ ]*/) != nil,
              let index = columns.firstIndex(where: { $0.utf8.elementsEqual(column.utf8) }),
              Set(headers).count == headers.count else { return nil }
        let name = headers[index]
        let aliases = Self.measureUnits.first { $0.contains(name) } ?? [name]
        let unitColumns = headers.indices.filter {
            ["currency","currency_code","currencycode","currency code","币种","货币","货币代码","unit","units","单位"].contains(headers[$0])
        }
        guard unitColumns.count <= 1, !unitColumns.contains(index) else { return nil }
        var unit: String?
        if let i = unitColumns.first {
            let values = Set(rows.map { Self.normalizedCell($0[i]) })
            guard values.count == 1, let value = values.first else { return nil }
            let isUnit = ["unit","units","单位"].contains(headers[i])
            if !isUnit || !aliases.contains(value) {
                guard ["amount","cost","price","金额","费用","支出"].contains(name),
                      Locale.commonISOCurrencyCodes.contains(value.uppercased()) else { return nil }
                unit = value.uppercased()
            }
        }
        for i in headers.indices where i != index && !unitColumns.contains(i) {
            // Unknown dimensions may be units, filters or a second measure.
            // Refuse to collapse them absent an explicit column role.
            guard Self.dimensions.contains(headers[i]) ||
                    Self.measureUnits.contains(where: { $0.contains(headers[i]) }) else { return nil }
            for row in rows {
                let label = Self.normalizedCell(row[i])
                if ["total","subtotal","grand total","合计","小计","总计"].contains(label) { return nil }
            }
        }
        var total = Decimal.zero
        for row in rows {
            let raw = row[index]
            guard raw.utf8.count <= 32, raw.wholeMatch(of: /[+-]?[0-9]{1,16}(?:\.[0-9]{1,12})?/) != nil,
                  var value = Decimal(string: raw, locale: Locale(identifier: "en_US_POSIX")) else { return nil }
            var sum = Decimal.zero
            guard NSDecimalAdd(&sum, &total, &value, .plain) == .noError else { return nil }
            total = sum
        }
        let value = NSDecimalNumber(decimal: total).stringValue
        let label = unit.map { "\(column) (\($0))" } ?? column
        return chinese ? "所选 CSV 的 \(rows.count) 行 \(label) 合计 \(value)。"
            : "Total for \(label) across \(rows.count) CSV rows: \(value)."
    }

    private static func normalizedCell(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private static let dimensions: Set<String> = [
        "day", "date", "month", "year", "category", "group", "name", "label", "activity", "id", "item", "product",
        "日", "日期", "星期", "周几", "月份", "年", "类别", "分类", "名称", "活动", "项目", "产品"
    ]

    private static let measureUnits: [Set<String>] = [
        ["minutes", "minute", "分钟"], ["hours", "hour", "小时"], ["seconds", "second", "秒"]
    ]
}
