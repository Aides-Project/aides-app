import Foundation

/// A narrow request for one column of one complete selected CSV. Reject
/// filtered, grouped, multi-part and instructional questions rather than
/// silently replacing a normal answer with a sum over a different range.
struct VerifiedCSVSum: Sendable {
    let column: String
    let twoDays: Bool
    let chinese: Bool

    static func request(_ question: String) -> Self? {
        guard question.utf8.count <= 1024 else { return nil }
        let text = question.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.range(of: #"不要|无需|别|禁止|请勿|如何|怎么|只计算|仅计算|除去|排除|忽略|筛选|按.+分组"#,
                         options: .regularExpression) == nil else { return nil }
        let clauses = text.split(whereSeparator: { "。,，.?!？！;；\n".contains($0) })
        var result: Self?
        for clause in clauses {
            let part = String(clause).trimmingCharacters(in: .whitespaces)
            if part.wholeMatch(of: /(?:(?:please )?(?:give me|show|make|draw|plot) (?:a |the )?(?:line|bar|area|pie|donut|trend) (?:chart|graph)(?: and )?)?(?:export (?:the )?csv)?/) != nil ||
                part.wholeMatch(of: /(?:请)?(?:给我|绘制|画|展示|生成)?(?:一张)?(?:折线图|柱状图|趋势图|饼图|面积图|环形图)?(?:并)?(?:导出\s*csv)?/) != nil {
                continue
            }
            guard result == nil else { return nil }
            if let m = part.wholeMatch(of: /(?:please )?(?:(?:reply|answer) in (?:one|a single) sentence with |(?:give me|calculate|show|what is) )?(?:the )?(?:sum|total)(?: of)? (?:the )?(?:number of )?(?:practice )?(?:column )?([a-z][a-z0-9_]{0,47})(?: column)?(?: (?:for|across|over) (both days|all rows|all days))?/) {
                result = Self(column: String(m.1), twoDays: m.2 == "both days", chinese: false)
            } else if let m = part.wholeMatch(of: /(?:请)?(?:用一句话回答)?(两天|这两天)?(?:一共|总共|共|合计)(?:练习|训练)?(?:了)?(?:几|多少)(分钟|小时|秒)/) {
                result = Self(column: String(m.2), twoDays: m.1 != nil, chinese: true)
            } else if let m = part.wholeMatch(of: /(?:请)?(?:用一句话回答)?(?:计算|将|把|对)?\s*([a-z][a-z0-9_]{0,47}|[\p{Han}]{1,12}?)\s*列(?:的|进行)?(?:求和|总和|合计|加总)(?:是多少)?/) {
                result = Self(column: String(m.1), twoDays: false, chinese: true)
            } else { return nil }
        }
        return result
    }

    var unavailable: String {
        chinese ? "无法核实合计。请确认所选 CSV 的列名、范围、非空数值和单位是否一致。"
            : "I couldn’t verify the total. Check the selected CSV’s column, range, missing values and units."
    }

    func answer(_ table: VerifiedReplyTable) -> String? {
        let headers = table.columns.map(Self.normalize)
        let aliases = Self.units.first { $0.contains(column) } ?? [column]
        let measures = headers.indices.filter { aliases.contains(headers[$0]) }
        guard Set(headers).count == headers.count, measures.count == 1, let index = measures.first else { return nil }
        let days = headers.indices.filter { ["day","date","日","日期","星期","周几"].contains(headers[$0]) }
        if twoDays {
            guard days.count == 1, let day = days.first, table.rows.count == 2 else { return nil }
            let names = table.rows.map { Self.normalize($0[day]) }
            guard Set(names).count == 2, !names.contains("") else { return nil }
        }
        let unitColumns = headers.indices.filter {
            ["currency","currency_code","currencycode","currency code","币种","货币","货币代码","unit","units","单位"].contains(headers[$0])
        }
        guard unitColumns.count <= 1, !unitColumns.contains(index) else { return nil }
        var unit: String?
        if let i = unitColumns.first {
            let values = Set(table.rows.map { Self.normalize($0[i]) })
            guard values.count == 1, let value = values.first else { return nil }
            let isUnit = ["unit","units","单位"].contains(headers[i])
            if !isUnit || !aliases.contains(value) {
                guard ["amount","cost","price","金额","费用","支出"].contains(column),
                      Locale.commonISOCurrencyCodes.contains(value.uppercased()) else { return nil }
                unit = value.uppercased()
            }
        }
        for i in headers.indices where i != index && !unitColumns.contains(i) {
            // Unknown dimensions may be units, filters or a second measure.
            // Refuse to collapse them absent an explicit column role.
            guard Self.dimensions.contains(headers[i]) ||
                    Self.units.contains(where: { $0.contains(headers[i]) }) else { return nil }
            for row in table.rows {
                let label = Self.normalize(row[i])
                if ["total","subtotal","grand total","合计","小计","总计"].contains(label) { return nil }
            }
        }
        var total = Decimal.zero
        for row in table.rows {
            let raw = row[index]
            guard raw.utf8.count <= 32, raw.wholeMatch(of: /[+-]?[0-9]{1,16}(?:\.[0-9]{1,12})?/) != nil,
                  var value = Decimal(string: raw, locale: Locale(identifier: "en_US_POSIX")) else { return nil }
            var sum = Decimal.zero
            guard NSDecimalAdd(&sum, &total, &value, .plain) == .noError else { return nil }
            total = sum
        }
        let value = NSDecimalNumber(decimal: total).stringValue
        let label = unit ?? column
        if chinese {
            return twoDays ? "两天合计 \(value) \(label)。" : "所选 CSV 的 \(table.rows.count) 行合计 \(value) \(label)。"
        }
        return twoDays ? "Total for both days is \(value) \(label)." : "Total across \(table.rows.count) rows is \(value) \(label)."
    }

    private static func normalize(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private static let dimensions: Set<String> = [
        "day", "date", "month", "year", "category", "group", "name", "label", "id", "item", "product",
        "日", "日期", "星期", "周几", "月份", "年", "类别", "分类", "名称", "项目", "产品"
    ]

    private static let units: [Set<String>] = [
        ["minutes", "minute", "分钟"], ["hours", "hour", "小时"], ["seconds", "second", "秒"]
    ]
}
