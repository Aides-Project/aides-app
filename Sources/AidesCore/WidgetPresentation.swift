import Foundation

/// Pure sample content. Rows carry only parameterless message references, never
/// live data, source definitions, bindings or expressions to be evaluated.
package struct WidgetPresentation: Sendable, Equatable {
    package struct Row: Sendable, Equatable {
        package let title: String
        package let value: String
        package let detail: String?
    }

    package let size: WidgetGridSize
    package let rows: [Row]
    private let limits: [WidgetGridSize: Int]
    private static var invalid: StorageError { StorageError("layout: widgetPresentation") }

    /// Negotiate this optional field separately from execution requirements:
    /// an older peer can still use the package's ordinary pages.
    package static func negotiated(with advertised: ComponentJSON?) -> Bool {
        let key = HostCapability.widgetPresentation
        return HostCapability.advertisement[key]?.intValue == 1 && advertised?[key]?.intValue == 1
    }

    package static func rowLimit(for size: WidgetGridSize) -> Int {
        switch size {
        case .small: 1
        case .medium: 3
        case .large: 6
        }
    }

    package func maxRows(for size: WidgetGridSize) -> Int {
        limits[size] ?? Self.rowLimit(for: size)
    }

    /// Accept either a full widget page or the catalog's two-field projection.
    /// Absence denotes a legacy template. A malformed declaration never does.
    package static func parse(_ page: ComponentJSON) throws -> Self? {
        guard page.objectValue != nil else { throw invalid }
        let size = page["size"]?.stringValue.flatMap(WidgetGridSize.init(rawValue:))
        guard page["size"] == nil || size != nil else { throw invalid }
        guard let declaration = page["widgetPresentation"] else { return nil }
        guard let size, let fields = declaration.objectValue, fields.count == 3,
              fields["version"]?.intValue == 1,
              let variants = fields["variants"]?.objectValue, variants.count == WidgetGridSize.allCases.count,
              let sample = fields["sample"], sample.objectValue?.count == 1,
              let values = sample["rows"]?.arrayValue, (1...6).contains(values.count) else { throw invalid }
        var limits = [WidgetGridSize:Int]()
        for variant in WidgetGridSize.allCases {
            guard let spec = variants[variant.rawValue], spec.objectValue?.count == 1,
                  let count = spec["maxRows"]?.intValue, (1...rowLimit(for: variant)).contains(count)
            else { throw invalid }
            limits[variant] = count
        }
        func message(_ value: ComponentJSON?) throws -> String {
            guard let token = value?.stringValue, token.hasPrefix(ComponentMessages.marker),
                  ComponentMessages.validKey(String(token.dropFirst(ComponentMessages.marker.count)))
            else { throw invalid }
            return token
        }
        let rows = try values.map { item -> Row in
            guard let fields = item.objectValue, Set(fields.keys).isSubset(of: ["title","value","detail"])
            else { throw invalid }
            return try Row(title: message(fields["title"]), value: message(fields["value"]),
                           detail: fields["detail"].map { try message($0) })
        }
        guard try JSONEncoder().encode(sample).count <= 4096 else { throw invalid }
        return Self(size: size, rows: rows, limits: limits)
    }

    /// Server installation and local preview use the same caller and ABI checks.
    package static func validatePage(_ page: ComponentJSON, caller: String, minimum: String?) throws {
        guard page["widgetPresentation"] != nil else {
            if page["size"] != nil { _ = try parse(page) }
            return
        }
        guard caller == "widget", let minimum, !minimum.prefix(while: { $0 != "+" }).contains("-"),
              try !ComponentVersion.precedes(minimum, HostCapability.widgetsAndConnectorsMinimum),
              try ComponentVersion.supports(minimum) else { throw invalid }
    }

    package var messageKeys: Set<String> {
        var keys = Set<String>()
        for row in rows {
            for case let token? in [row.title, row.value, row.detail] {
                keys.insert(String(token.dropFirst(ComponentMessages.marker.count)))
            }
        }
        return keys
    }

    private static let forbiddenPrefixes = [ComponentMessages.marker,"$state.","$row.","$data.","$result."]
    private static let blanks = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\u{FEFF}"))
    private static let markup = CharacterSet(charactersIn: "{}<>")

    /// Check every supplied translation, including languages other than the
    /// current UI language. Missing optional translations fall back to English.
    package func validate(locales: [String:ComponentJSON]) throws {
        for key in messageKeys {
            guard locales["en"]?[key] != nil else { throw Self.invalid }
            for table in locales.values {
                guard let value = table[key] else { continue }
                guard let text = value.stringValue, text.utf8.count <= 256,
                      !text.trimmingCharacters(in: Self.blanks).isEmpty,
                      !text.utf8.contains(where: { $0 < 32 || $0 == 127 }),
                      text.rangeOfCharacter(from: Self.markup) == nil,
                      !text.contains("://"),
                      !Self.forbiddenPrefixes.contains(where: { text.utf8.starts(with: $0.utf8) })
                else { throw Self.invalid }
            }
        }
    }
}
