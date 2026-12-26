import AidesCore
import Foundation

extension ComponentPage {
    /// Use only the current host-projected source and operation. Never derive
    /// a profile from a page name, a result field or an untrusted response.
    func resultLabels(for node: ComponentJSON, actionID: String?, connector: ComponentJSON?,
                      webDAVOperations: Set<String> = []) -> [String:[String]] {
        if localized, !webDAVOperations.isEmpty {
            let source: ComponentJSON?
            if node.text("type") == "result" {
                guard let actionID, node.text("action") == actionID else { return [:] }
                source = action(actionID)
            } else {
                source = sources.first { $0.fieldID == node.text("source") }
            }
            if let operation = source?["operation"]?.stringValue, webDAVOperations.contains(operation) {
                return ComponentMessages.driveLabels("webdav")
            }
        }
        guard localized, node.text("type") == "result", let actionID, node.text("action") == actionID,
              let operation = action(actionID)?["operation"]?.stringValue,
              let connector, connector.flag("enabled"), connector.strings("resources").contains("apple"),
              connector.strings("operations").contains(operation), let source = connector["apple"],
              let revision = source["revision"]?.intValue, connector["version"]?.intValue == revision,
              source.strings("actions").contains(operation),
              let route = AppleRoute.resolve(profile:source.text("profile"), operation:operation),
              route.callers.contains("view") else { return [:] }
        if route.profile == "apple.numbers" {
            guard node.text("itemsKey") == "cells" else { return [:] }
        } else if node["itemsKey"] != nil { return [:] }
        return route.resultLabels
    }
}

struct PageColumn {
    let key: String
    let spec: ComponentJSON
    let label: String
    let unit: String?
    let unitOne: String?
    var emptyText: String?
    private let choices: [String:String]
    private let messages: ComponentCopy?
    var detailOnly: Bool { spec.flag("detail") }
    var format: String { spec.text("format") }
    var numeric: Bool { ["decimal","currency","percent"].contains(format) }

    init(_ key: String, in node: ComponentJSON, page: ComponentPage, drive: ComponentDriveActions? = nil,
         resultLabels: [String:[String]] = [:]) {
        self.key = key
        spec = node["columns"]?[key] ?? .null
        label = page.localize(spec["label"]?.stringValue ?? key)
        messages = page.localized ? page.copy : nil
        // An explicit editor mapping translates only fixed option labels.
        // Identifiers and raw data remain unchanged for operations and review.
        var lookup = drive?.labels(for:key,copy:page.copy) ?? [:]
        if let entries = resultLabels[key], let messages {
            for entry in entries {
                lookup[entry] = messages.message("ui." + key + "." + entry)
            }
        }
        if let editor = node.items("children").first(where:{ $0.text("initialField") == key }) {
            for (value, label) in zip(editor.strings("options"),editor.strings("optionLabels")) {
                lookup[value] = page.localize(label)
            }
        }
        choices = lookup
        unit = spec["unit"]?.stringValue.map(page.localize)
        unitOne = spec["unitOne"]?.stringValue.map(page.localize)
    }

    /// A result card may reuse display metadata, never the page's sources,
    /// templates or editor actions. Keys remain complete field paths.
    init(path: String, labels: ComponentJSON) {
        key = path
        emptyText = "—"
        let copy = labels.componentCopy
        messages = copy
        spec = labels["columns"]?[path] ?? .null
        let raw = spec["label"]?.stringValue ?? path
        label = copy.resolve(raw)
        unit = spec["unit"]?.stringValue.map { copy.resolve($0) }
        unitOne = spec["unitOne"]?.stringValue.map { copy.resolve($0) }
        choices = (labels["choices"]?[path]?.objectValue ?? [:]).compactMapValues { value in
            value.stringValue.map { copy.resolve($0) }
        }
    }

    private static func timestamp(_ value: String) -> Date? {
        let parser = ISO8601DateFormatter()
        if value.contains(".") { parser.formatOptions.insert(.withFractionalSeconds) }
        return parser.date(from:value)
    }

    func display(_ value: ComponentJSON?, locale: Locale = L10n.locale) -> String {
        guard let value, value != .null else { return "—" }
        let text = value.printable
        if text.isEmpty, let emptyText { return emptyText }
        if let label = choices[text] { return label }
        if numeric {
            guard text.utf8.count <= 40, text.wholeMatch(of: /-?[0-9]{1,28}(?:\.[0-9]{1,8})?/) != nil,
                  let amount = Decimal(string: text, locale: Locale(identifier:"en_US_POSIX")) else { return text }
            let scale = spec["scale"]?.intValue ?? 2
            var number = format == "percent" ? amount * 100 : amount
            var rounded = Decimal()
            NSDecimalRound(&rounded, &number, scale, .plain)
            let parts = String(describing: abs(rounded)).split(separator: ".")
            guard let integer = parts.first else { return text }
            let fraction = parts.count > 1 ? String(parts[1]) : ""
            var digits = ""
            for (offset, digit) in integer.enumerated() {
                if offset > 0, (integer.count - offset).isMultiple(of: 3) {
                    digits += locale.groupingSeparator ?? ","
                }
                digits.append(digit)
            }
            if scale > 0 {
                digits += (locale.decimalSeparator ?? ".") + fraction + String(repeating: "0", count: max(0, scale - fraction.count))
            }
            let sign = rounded < 0 ? "−" : (rounded > 0 && spec.flag("signed") ? "+" : "")
            let prefix = format == "currency" ? spec.text("currency") + " " : ""
            let suffix = format == "percent" ? "%" : ""
            if let messages, let template = spec["unit"]?.stringValue, template.hasPrefix(ComponentMessages.marker) {
                return messages.resolve(template, values: ["count":sign + prefix + digits + suffix],
                                        count: NSDecimalNumber(decimal: rounded).doubleValue)
            }
            let countUnit = abs(rounded) == 1 ? (unitOne ?? unit) : unit
            return sign + prefix + digits + suffix + (countUnit.map { " " + $0 } ?? "")
        }
        if format == "date", let date = CivilDate.parse(text) {
            return date.formatted(.dateTime.year().month(.abbreviated).day().locale(locale))
        }
        if format == "dateTime", let date = Self.timestamp(text) {
            let utc = spec.text("timeZone") == "UTC"
            let formatter = DateFormatter()
            formatter.locale = locale
            formatter.timeZone = utc ? TimeZone(secondsFromGMT: 0) : TimeZone.current
            formatter.dateStyle = .medium
            formatter.timeStyle = .short
            return formatter.string(from: date) + (utc ? " UTC" : "")
        }
        if case let .bool(flag) = value {
            guard let messages else { return flag ? L10n.text("Yes") : L10n.text("No") }
            if let label = messages.message(flag ? "ui.bool.true" : "ui.bool.false") { return label }
            // Optional host labels follow the first locale this component actually supplies.
            let language = Locale.Language(identifier: messages.languages.first ?? "en")
            let simplified = language.languageCode?.identifier == "zh" && language.script?.identifier == "Hans"
            return L10n.lookup(flag ? "Yes" : "No", language: simplified ? .simplifiedChinese : .english)
        }
        return text
    }
}

/// One shared axis for all values. Normalize before adding magnitudes to avoid overflow.
struct SignedAxis {
    let zero: Double
    private let extent: Double
    private let span: Double
    init(_ values: [Double]) {
        let finite = values.filter(\.isFinite)
        let left = max(0, -(finite.min() ?? 0))
        let right = max(0, finite.max() ?? 0)
        extent = max(left, right) == 0 ? 1 : max(left, right)
        let normalized = left / extent + right / extent
        span = normalized == 0 ? 1 : normalized
        zero = normalized == 0 ? 0.5 : left / extent / span
    }

    func position(_ value: Double) -> Double {
        guard value.isFinite else { return zero }
        return min(1, max(0, zero + value / extent / span))
    }
}

/// All-day values are Gregorian calendar keys, never elapsed seconds since UTC midnight.
enum CivilDate {
    static var calendar: Calendar {
        var result = Calendar(identifier:.gregorian)
        result.timeZone = .current
        return result
    }

    static func range(from first: Date, through last: Date, locale: Locale) -> String {
        let full = Date.FormatStyle.dateTime.year().month(.abbreviated).day().locale(locale)
        let short = Date.FormatStyle.dateTime.month(.abbreviated).day().locale(locale)
        let sameYear = calendar.isDate(first, equalTo: last, toGranularity: .year)
        return first.formatted(sameYear ? short : full) + " – " + last.formatted(full)
    }

    static func key(_ date: Date) -> String {
        let parts = calendar.dateComponents([.year,.month,.day], from: date)
        return String(format:"%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }

    static func parse(_ text: String) -> Date? {
        let parts = text.split(separator:"-").compactMap { Int($0) }
        guard parts.count == 3, (1...9999).contains(parts[0]), (1...12).contains(parts[1]),
              (1...31).contains(parts[2]),
              let date = calendar.date(from:DateComponents(year:parts[0],month:parts[1],day:parts[2],hour:12)),
              key(date) == text else { return nil }
        return date
    }
}

struct CalendarDraft: Identifiable {
    let id = UUID()
    let original: ComponentJSON?
    var day: Date
    var title: String

    init(day: Date, original: ComponentJSON? = nil) {
        self.day = day
        self.original = original
        title = original?.text("title") ?? ""
    }

    var record: ComponentJSON {
        let row = original ?? .object(["id":.string(id.uuidString),"title":.string(title.trimmingCharacters(in:.whitespacesAndNewlines))])
        return row.updating("date",.string(CivilDate.key(day)))
    }
}
